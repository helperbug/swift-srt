#!/usr/bin/env python3
"""Mac SwiftSrt <-> ROCK libsrt, with byte-exact verification and bounded runs."""
import argparse
import concurrent.futures
import hashlib
import json
from pathlib import Path
import select
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Interop/rock-peer"))
from peer import feed
from fixture import baseline
from remote import Remote
from impair import Proxy


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--host", default="192.168.1.94")
    p.add_argument("--user", default="zetta")
    p.add_argument("--control-path", help="existing authenticated SSH control socket")
    p.add_argument("--bin", type=Path, default=ROOT / ".build/debug")
    p.add_argument("--seconds", type=float, default=6)
    p.add_argument("--bitrate", type=int, default=30_000_000, help="numbered payload rate with --synthetic; real video uses the 30 Mb/s mux baseline")
    p.add_argument("--latency", type=int, default=1000)
    p.add_argument("--streams", type=int, default=1)
    p.add_argument("--base-port", type=int, default=24700)
    p.add_argument("--case", dest="cases", action="append", choices=[f"{d}-{m}" for d in ("send", "receive") for m in ("caller", "listener", "rendezvous")])
    p.add_argument("--encryption", choices=["both", "clear", "aes"], default="both")
    p.add_argument("--burst", action="store_true")
    p.add_argument("--synthetic", action="store_true", help="use numbered payloads instead of the default real 4K30 fixture")
    p.add_argument("--key-refresh", type=int, default=8192)
    p.add_argument("--key-preannounce", type=int, default=2048)
    p.add_argument("--max-bandwidth", type=int, help="Swift sender data bytes/s, including SRT headers and repairs")
    p.add_argument("--loss", type=float, default=0)
    p.add_argument("--delay-ms", type=float, default=0)
    p.add_argument("--jitter-ms", type=float, default=0)
    p.add_argument("--link-mbps", type=float, default=0)
    p.add_argument("--work", type=Path)
    a = p.parse_args()
    if not (0 < a.seconds <= 86400 and a.bitrate > 0 and 1 <= a.streams <= 64 and 0 <= a.loss < 1
            and min(a.delay_ms, a.jitter_ms, a.link_mbps) >= 0 and 1 <= a.base_port <= 65000 - 10 * a.streams):
        p.error("invalid duration, rate, stream count, impairment or port range")
    if a.key_refresh < 3 or not 0 < a.key_preannounce < a.key_refresh / 2:
        p.error("invalid key rotation window")
    work = a.work or Path(tempfile.mkdtemp(prefix="swift-srt-rock-"))
    work.mkdir(parents=True, exist_ok=True)
    ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "HostKeyAlias=sentinel-rock5t",
           "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={ROOT / 'Interop/rock-peer/known_hosts'}",
           "-o", "GlobalKnownHostsFile=/dev/null"]
    if a.control_path:
        ssh += ["-S", a.control_path]
    ssh += [f"{a.user}@{a.host}"]
    remote_path = ".local/share/swift-srt-peer/peer.py"
    # Send code over authenticated stdin; credentials never enter the harness.
    subprocess.run(ssh + ["mkdir -p .local/share/swift-srt-peer && cat > " + shlex.quote(remote_path)],
                   input=(ROOT / "Interop/rock-peer/peer.py").read_bytes(), check=True, timeout=15)
    fixture = metadata = None
    remote_fixture = ".local/share/swift-srt-peer/baseline-4k30.ts"
    if not a.synthetic:
        fixture, metadata = baseline(ROOT, a.bin, a.seconds)
        remote_fixture = ".local/share/swift-srt-peer/" + fixture.name
        a.seconds = metadata["seconds"]
        a.bitrate = round(fixture.stat().st_size * 8 / a.seconds)
        a.burst = True
        with fixture.open("rb") as source:
            subprocess.run(ssh + ["cat > " + shlex.quote(remote_fixture)], stdin=source, check=True, timeout=120)
    subprocess.run(ssh + ["cat > .local/share/swift-srt-peer/multiplex.py"],
                   input=(ROOT / "Interop/rock-peer/multiplex.py").read_bytes(), check=True, timeout=15)
    version = subprocess.check_output(ssh + [".local/share/swift-srt-peer/root/usr/bin/srt-live-transmit -version"], stderr=subprocess.STDOUT, timeout=15).decode().strip()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect((a.host, 9))
        local_ip = route.getsockname()[0]
    impaired = any([a.loss, a.delay_ms, a.jitter_ms, a.link_mbps])
    cases = a.cases or [f"{d}-{m}" for d in ("send", "receive") for m in ("caller", "listener", "rendezvous")]
    if impaired and any("rendezvous" in case for case in cases):
        p.error("select caller/listener cases when using the test proxy")

    bridge = Remote(ssh)

    def run(case, encrypted, stream):
        direction, mode = case.split("-")
        label = f"{case}-{'aes' if encrypted else 'clear'}-{stream}"
        port = a.base_port + stream * 10
        local_port, remote_port, proxy_port, feed_port = port, port + 2, port + 4, port + 6
        log_path, capture = work / (label + ".log"), work / (label + ".ts")
        remote_mode = "rendezvous" if mode == "rendezvous" else ("listener" if mode == "caller" else "caller")
        target = (a.host, remote_port) if mode == "caller" else ("127.0.0.1", local_port)
        proxy = Proxy(proxy_port, target, loss=a.loss, delay=a.delay_ms, jitter=a.jitter_ms, mbps=a.link_mbps, seed=42 + stream) if impaired else None
        peer_host = "127.0.0.1" if impaired and mode == "caller" else a.host
        peer_port = proxy_port if impaired and mode == "caller" else remote_port
        remote_target_port = proxy_port if impaired and mode == "listener" else local_port
        command = [str(a.bin / ("srt-send" if direction == "send" else "srt-receive")), "--seconds", str(a.seconds + 30), "--once", "--latency", str(a.latency)]
        if direction == "send":
            command += ["--from", str(feed_port)]
            if a.max_bandwidth:
                command += ["--max-bandwidth", str(a.max_bandwidth)]
        else:
            command += ["--out", str(capture)]
        if mode == "caller":
            command += ["--to", f"{peer_host}:{peer_port}"]
        elif mode == "listener":
            command += ["--listen" if direction == "send" else "--port", str(local_port)]
        else:
            command += ["--rendezvous", f"{a.host}:{remote_port}", "--local" if direction == "send" else "--port", str(local_port)]
        remote_args = ["python3", "-u", remote_path, "--direction", "receive" if direction == "send" else "send", "--mode", remote_mode,
                       "--port", str(remote_port), "--peer", local_ip, "--peer-port", str(remote_target_port), "--seconds", str(a.seconds),
                       "--bitrate", str(a.bitrate), "--latency", str(a.latency)]
        if encrypted:
            command += ["--passphrase", "correct-horse-battery", "--pbkeylen", "32"]
            if direction == "send":
                command += ["--km-refresh", str(a.key_refresh), "--km-preannounce", str(a.key_preannounce)]
            remote_args += ["--encrypted", "--key-refresh", str(a.key_refresh), "--key-preannounce", str(a.key_preannounce)]
        if fixture:
            remote_args += ["--fixture", remote_fixture]
        if a.burst:
            remote_args += ["--burst"]
        local = remote = None
        sampled = threading.Event()
        memory = []
        cpu = []
        sampler = None
        result = {"case": label, "passed": False}
        try:
            with log_path.open("w") as log:
                if mode != "caller":
                    local = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
                    time.sleep(.3)
                remote = bridge.launch(remote_args[3:])
                remote.ready()
                if local is None:
                    local = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
                def sample_memory():
                    start = time.monotonic()
                    while not sampled.is_set() and local.poll() is None:
                        value = subprocess.run(["ps", "-o", "rss=,%cpu=", "-p", str(local.pid)], capture_output=True, text=True)
                        values = value.stdout.split()
                        if len(values) == 2:
                            elapsed = round(time.monotonic() - start, 2)
                            memory.append([elapsed, int(values[0])])
                            cpu.append([elapsed, float(values[1])])
                        sampled.wait(1)
                sampler = threading.Thread(target=sample_memory, daemon=True)
                sampler.start()
                deadline = time.monotonic() + 12
                while time.monotonic() < deadline:
                    text = log_path.read_text()
                    if "ready socket" in text or "⇄ socket" in text:
                        break
                    if local.poll() is not None:
                        raise RuntimeError("Swift peer exited during handshake")
                    time.sleep(.05)
                else:
                    raise RuntimeError("handshake readiness timeout")
                remote.write("START\n")
                if direction == "send":
                    expected = feed(feed_port, a.seconds, a.bitrate, a.burst, fixture)
                    time.sleep(a.latency / 1000 + 1.5)
                    remote.write("STOP\n")
                remote.wait(timeout=a.seconds + 20)
                stdout = remote.output()
                reference = json.loads(stdout.strip().splitlines()[-1])
                (work / (label + ".peer.log")).write_text(reference.pop("log", ""))
                local.wait(timeout=10)
                if direction == "receive":
                    expected = reference
                    digest = hashlib.sha256()
                    with capture.open("rb") as captured:
                        for chunk in iter(lambda: captured.read(1 << 20), b""):
                            digest.update(chunk)
                    actual = {"bytes": capture.stat().st_size, "sha256": digest.hexdigest()}
                else:
                    actual = reference
                result.update(expected=expected, actual=actual, localExit=local.returncode)
                result["passed"] = local.returncode == 0 and reference["peerExit"] == 0 and reference.get("peerInputDrops", 0) == 0 and expected["bytes"] > 0 and all(expected[k] == actual[k] for k in ("bytes", "sha256"))
        except Exception as error:
            result["error"] = str(error)
        finally:
            sampled.set()
            if sampler:
                sampler.join(timeout=2)
            result["localRSSKiB"] = memory
            result["localCPUPercent"] = cpu
            if remote:
                remote.stop()
            if local and local.poll() is None:
                local.terminate()
                try:
                    local.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    local.kill()
                    local.wait()
            if proxy:
                proxy.close()
                result["proxy"] = proxy.stats
        print(("PASS" if result["passed"] else "FAIL") + " " + label + " " + json.dumps(result.get("error", result.get("actual", {}))), flush=True)
        return result

    results = []
    for case in cases:
        for encrypted in ([False, True] if a.encryption == "both" else [a.encryption == "aes"]):
            with concurrent.futures.ThreadPoolExecutor(max_workers=a.streams) as pool:
                results.extend(pool.map(lambda stream: run(case, encrypted, stream), range(a.streams)))
    bridge.close()
    report = {"host": a.host, "localIP": local_ip, "peerVersion": version, "fixture": metadata, "configuration": vars(a) | {"bin": str(a.bin), "work": str(work)}, "results": results}
    (work / "results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(f"{sum(r['passed'] for r in results)}/{len(results)} passed; evidence: {work}")
    return 0 if all(r["passed"] for r in results) else 1

if __name__ == "__main__":
    raise SystemExit(main())
