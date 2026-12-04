#!/usr/bin/env python3
"""Exercise ROCK SRT -> MPEG-TS -> H.264 -> native display, with decoded readback."""
import argparse
from pathlib import Path
import select
import shlex
import socket
import subprocess
import tempfile
import time
import sys
import json
import re

ROOT = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser(description=__doc__)
p.add_argument("--control-path", required=True)
p.add_argument("--bin", type=Path, default=ROOT / ".build/release")
p.add_argument("--work", type=Path)
a = p.parse_args()
work = a.work or Path(tempfile.mkdtemp(prefix="swift-srt-rock-video-"))
work.mkdir(parents=True, exist_ok=True)
ssh = ["ssh", "-S", a.control_path, "-o", "BatchMode=yes", "-o", "HostKeyAlias=sentinel-rock5t", "-o", "StrictHostKeyChecking=yes",
       "-o", f"UserKnownHostsFile={ROOT / 'Interop/rock-peer/known_hosts'}", "-o", "GlobalKnownHostsFile=/dev/null", "zetta@192.168.1.94"]
sys.path.insert(0, str(ROOT / "Interop/rock-peer"))
from fixture import baseline
fixture, metadata = baseline(ROOT, a.bin, 6)
(work / "fixture.json").write_text(json.dumps(metadata, indent=2) + "\n")
remote_fixture = ".local/share/swift-srt-peer/clock-4k30.ts"
remote_code = ".local/share/swift-srt-peer/peer.py"
for source, target in [(fixture, remote_fixture), (ROOT / "Interop/rock-peer/peer.py", remote_code)]:
    subprocess.run(ssh + ["cat > " + shlex.quote(target)], input=source.read_bytes(), check=True, timeout=15)
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
    route.connect(("192.168.1.94", 9))
    local_ip = route.getsockname()[0]
command = ["python3", "-u", remote_code, "--direction", "send", "--mode", "listener", "--port", "24900", "--peer", local_ip,
           "--peer-port", "24902", "--fixture", remote_fixture, "--bitrate", str(int(fixture.stat().st_size * 8 / metadata["seconds"])), "--encrypted", "--latency", "200"]
peer = player = None
try:
    peer = subprocess.Popen(ssh + [shlex.join(command)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if not select.select([peer.stdout], [], [], 10)[0] or peer.stdout.readline().strip() != "READY":
        raise RuntimeError("ROCK peer failed to start")
    with (work / "player.log").open("w") as log:
        player = subprocess.Popen([str(a.bin / "srt-player"), "--url", "srt://192.168.1.94:24900?latency=200&passphrase=correct-horse-battery&pbkeylen=32",
                                   "--smoke-test", "--smoke-snapshot", str(work / "last-picture.png"), "--trace", str(work / "timing.csv")], stdout=log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline and "SRT_PLAYER_READY" not in (work / "player.log").read_text():
            if player.poll() is not None:
                raise RuntimeError("player exited before connecting: " + (work / "player.log").read_text().strip())
            time.sleep(.05)
        if "SRT_PLAYER_READY" not in (work / "player.log").read_text():
            raise RuntimeError("player readiness timeout")
        peer.stdin.write("START\n")
        peer.stdin.flush()
        player.wait(timeout=20)
        peer.wait(timeout=10)
        (work / "peer.json").write_text(peer.stdout.read())
        (work / "peer.log").write_text(peer.stderr.read())
        player_log = (work / "player.log").read_text()
        print(player_log)
        print(f"evidence: {work}")
        # PNG IHDR is the decoded image size, independent of the window size.
        picture = work / "last-picture.png"
        snapshot = picture.read_bytes() if picture.exists() else b""
        dimensions = tuple(int.from_bytes(snapshot[i:i+4], "big") for i in (16, 20)) if snapshot.startswith(b"\x89PNG\r\n\x1a\n") else None
        counters = re.search(r"SRT_PLAYER_SMOKE (PASS|FAIL) enqueued=(\d+) pictureChanges=(\d+) rejected=(\d+)", player_log)
        reference = json.loads((work / "peer.json").read_text())
        result = {"fixture": metadata, "decodedDimensions": dimensions,
                  "enqueued": int(counters[2]) if counters else 0,
                  "pictureChanges": int(counters[3]) if counters else 0,
                  "rejected": int(counters[4]) if counters else None,
                  "playerExit": player.returncode, "peer": reference}
        result["passed"] = (player.returncode == 0 and peer.returncode == 0 and dimensions == (3840, 2160)
                            and result["enqueued"] >= int(metadata["nb_read_frames"]) - 2
                            and result["pictureChanges"] >= 3 and result["rejected"] == 0
                            and reference["peerExit"] == 0 and reference.get("peerInputDrops", 0) == 0)
        (work / "summary.json").write_text(json.dumps(result, indent=2) + "\n")
        print(("PASS " if result["passed"] else "FAIL ") + json.dumps(result))
        raise SystemExit(0 if result["passed"] else 1)
finally:
    for process in (peer, player):
        if process is not None and process.poll() is None:
            if process.stdin:
                process.stdin.close()
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
