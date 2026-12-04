"""Thread-safe controller for the one-channel reference-peer launcher."""
import json
import queue
import subprocess
import threading
import sys
from pathlib import Path

class Peer:
    def __init__(self, owner, identifier):
        self.owner, self.id = owner, identifier
        self.lines = queue.Queue()
        self.ended = threading.Event()
        self.returncode = None

    def ready(self, timeout=10):
        if self.lines.get(timeout=timeout) != 'READY':
            raise RuntimeError('reference peer failed to become ready')

    def write(self, text):
        self.owner.send({'op': 'write', 'id': self.id, 'text': text})

    def wait(self, timeout):
        if not self.ended.wait(timeout):
            raise subprocess.TimeoutExpired('reference peer', timeout)
        return self.returncode

    def output(self):
        result = []
        while not self.lines.empty():
            result.append(self.lines.get_nowait())
        return '\n'.join(result)

    def stop(self):
        if not self.ended.is_set():
            self.owner.send({'op': 'stop', 'id': self.id})
            self.wait(10)

class Remote:
    def __init__(self, ssh):
        self.lock = threading.Lock()
        self.peers = {}
        command = ssh + ['python3 -u .local/share/swift-srt-peer/multiplex.py'] if ssh else [sys.executable, '-u', str(Path(__file__).with_name('multiplex.py'))]
        self.process = subprocess.Popen(command,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        try:
            for line in self.process.stdout:
                message = json.loads(line)
                peer = self.peers[message['id']]
                if 'line' in message:
                    peer.lines.put(message['line'])
                else:
                    peer.returncode = message['exit']
                    peer.ended.set()
        finally:
            for peer in list(self.peers.values()):
                if not peer.ended.is_set():
                    peer.returncode = -1
                    peer.ended.set()

    def send(self, value):
        with self.lock:
            self.process.stdin.write(json.dumps(value) + '\n')
            self.process.stdin.flush()

    def launch(self, arguments):
        with self.lock:
            identifier = str(len(self.peers))
            peer = Peer(self, identifier)
            self.peers[identifier] = peer
        self.send({'op': 'launch', 'id': identifier, 'args': arguments})
        return peer

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            self.process.wait(timeout=5)
        self.reader.join(timeout=2)
