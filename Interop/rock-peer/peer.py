#!/usr/bin/env python3
"""Ephemeral libsrt reference peer; no service or system configuration changes."""
import argparse
from contextlib import nullcontext
import hashlib
import json
import os
import resource
import shutil
import threading
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time


def payload(index):
    return b"".join(b"\x47" + index.to_bytes(8, "big") + bytes([part]) + bytes([(index + part) % 256]) * 178 for part in range(7))


def feed(port, seconds, bitrate, burst=False, fixture=None, cancelled=None):
    rate = bitrate / (1316 * 8)
    count = int(seconds * rate)
    reference = hashlib.sha256()
    if fixture:
        count = (Path(fixture).stat().st_size + 1315) // 1316
    with (Path(fixture).open('rb') if fixture else nullcontext()) as source, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        start = time.monotonic()
        total = 0
        group = max(1, int(rate / 30)) if burst else 1
        for index in range(count):
            if cancelled is not None and cancelled.is_set():
                raise RuntimeError("controller disconnected")
            data = source.read(1316) if source else payload(index)
            udp.sendto(data, ("127.0.0.1", port))
            reference.update(data)
            total += len(data)
            if (index + 1) % group == 0:
                wait = start + (index + 1) / rate - time.monotonic()
                if wait > 0:
                    time.sleep(wait)
    return {"bytes": total, "sha256": reference.hexdigest()}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--direction", choices=["send", "receive"], required=True)
    p.add_argument("--mode", choices=["caller", "listener", "rendezvous"], required=True)
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--peer", required=True)
    p.add_argument("--peer-port", type=int, required=True)
    p.add_argument("--seconds", type=float, default=3)
    p.add_argument("--bitrate", type=int, default=2_000_000)
    p.add_argument("--latency", type=int, default=1000)
    p.add_argument("--encrypted", action="store_true")
    p.add_argument("--key-refresh", type=int, default=8192)
    p.add_argument("--key-preannounce", type=int, default=2048)
    p.add_argument("--burst", action="store_true")
    p.add_argument("--fixture")
    p.add_argument("--linger", type=float, default=1.5)
    a = p.parse_args()
    root = Path.home() / ".local/share/swift-srt-peer/root/usr"
    tool = root / "bin/srt-live-transmit"
    if not tool.exists():
        tool = Path(shutil.which('srt-live-transmit') or '/missing/srt-live-transmit')
    env = dict(os.environ, LD_LIBRARY_PATH=str(root / "lib/aarch64-linux-gnu"))
    address = f":{a.port}" if a.mode == "listener" else f"{a.peer}:{a.peer_port}"
    url = f"srt://{address}?mode={a.mode}&latency={a.latency}"
    if a.mode == "rendezvous":
        url += f"&port={a.port}"
    if a.encrypted:
        url += f"&passphrase=correct-horse-battery&pbkeylen=32&kmrefreshrate={a.key_refresh}&kmpreannounce={a.key_preannounce}"
    with tempfile.TemporaryDirectory(prefix="swift-srt-peer-") as directory:
        capture = Path(directory) / "capture.ts"
        log = Path(directory) / "peer.log"
        with capture.open("wb") as output, log.open("wb") as errors:
            args = [str(tool), "-q"]
            args += [f"udp://127.0.0.1:{a.port + 1}?rcvbuf=4194304", url] if a.direction == "send" else [url, "file://con"]
            started = time.monotonic()
            process = subprocess.Popen(args, stdout=output, stderr=errors, env=env)
            def stop():
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                    try:
                        process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
            def terminate(signum, frame):
                raise SystemExit(128 + signum)
            signal.signal(signal.SIGTERM, terminate)
            signal.signal(signal.SIGINT, terminate)
            try:
                print("READY", flush=True)
                if sys.stdin.readline().strip() != "START":
                    return
                if a.direction == "send":
                    cancelled = threading.Event()
                    def watch_controller():
                        sys.stdin.readline()
                        cancelled.set()
                    threading.Thread(target=watch_controller, daemon=True).start()
                    # The caller can report its handshake before libsrt has
                    # opened the UDP input. Let that local source settle first.
                    cancelled.wait(.25)
                    result = feed(a.port + 1, a.seconds, a.bitrate, a.burst, a.fixture, cancelled)
                    cancelled.wait(a.latency / 1000 + a.linger)
                else:
                    if sys.stdin.readline().strip() != "STOP":
                        return
                    result = None
                input_drops = 0
                if a.direction == "send" and Path('/proc/net/udp').exists():
                    for line in Path('/proc/net/udp').read_text().splitlines()[1:]:
                        fields = line.split()
                        if int(fields[1].split(':')[1], 16) == a.port + 1:
                            input_drops = int(fields[-1])
                stop()
                output.flush()
                if result is None:
                    digest = hashlib.sha256()
                    with capture.open("rb") as captured:
                        for chunk in iter(lambda: captured.read(1 << 20), b""):
                            digest.update(chunk)
                    result = {"bytes": capture.stat().st_size, "sha256": digest.hexdigest()}
                result["peerExit"] = process.returncode
                result["peerInputDrops"] = input_drops
                usage = resource.getrusage(resource.RUSAGE_CHILDREN)
                result["peerPeakRSSKiB"] = usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1)
                result["peerCPUSeconds"] = usage.ru_utime + usage.ru_stime
                result["peerWallSeconds"] = time.monotonic() - started
                result["log"] = log.read_text(errors="replace")[-8000:]
                print(json.dumps(result), flush=True)
            finally:
                stop()

if __name__ == "__main__":
    main()
