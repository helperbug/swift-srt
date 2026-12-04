#!/usr/bin/env python3
"""Run isolated reference peers through one SSH channel, without MaxSessions limits."""
import json
from pathlib import Path
import subprocess
import sys
import threading

peers = {}
lock = threading.Lock()

def emit(value):
    with lock:
        print(json.dumps(value), flush=True)

def watch(identifier, process):
    for line in process.stdout:
        emit({'id': identifier, 'line': line.rstrip('\n')})
    code = process.wait()
    process.stdout.close()
    process.stdin.close()
    emit({'id': identifier, 'exit': code})

try:
    for line in sys.stdin:
        message = json.loads(line)
        identifier = message['id']
        if message['op'] == 'launch':
            process = subprocess.Popen([sys.executable, '-u', str(Path(__file__).with_name('peer.py')), *message['args']],
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            peers[identifier] = process
            threading.Thread(target=watch, args=(identifier, process), daemon=True).start()
        elif message['op'] == 'write':
            process = peers[identifier]
            if process.poll() is None:
                process.stdin.write(message['text'])
                process.stdin.flush()
        elif message['op'] == 'stop':
            process = peers[identifier]
            if process.poll() is None:
                process.stdin.close()
except BrokenPipeError:
    pass
finally:
    for process in peers.values():
        if process.poll() is None:
            process.stdin.close()
    for process in peers.values():
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=5)
