#!/usr/bin/env python3
"""Ramp simultaneous native 4K30 decode/display, stopping at a measured failure."""
import argparse
import json
import hashlib
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Interop/rock-peer'))
from fixture import baseline
from remote import Remote

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--control-path')
p.add_argument('--local', action='store_true', help='isolate decoder/compositor capacity from the LAN with local libsrt sources')
p.add_argument('--bin', type=Path, default=ROOT / '.build/release')
p.add_argument('--start', type=int, default=2)
p.add_argument('--maximum', type=int, default=32)
p.add_argument('--step', type=int, default=1)
p.add_argument('--continue-on-failure', action='store_true', help='diagnostic overload sweep; failed tiers still fail the report')
p.add_argument('--seconds', type=float, default=20)
p.add_argument('--presentation-delay-ms', type=int, default=150)
p.add_argument('--work', type=Path)
a = p.parse_args()
if not a.local and not a.control_path:
    p.error('--control-path is required for ROCK tests')
if not 1 <= a.start <= a.maximum <= 64 or not 2 <= a.seconds <= 3600 or not 1 <= a.step <= 8:
    p.error('invalid stream count or duration')
work = a.work or Path(tempfile.mkdtemp(prefix='swift-srt-player-ramp-'))
work.mkdir(parents=True, exist_ok=True)
ssh = ['ssh', '-S', a.control_path or '', '-o', 'BatchMode=yes', '-o', 'HostKeyAlias=sentinel-rock5t',
       '-o', 'StrictHostKeyChecking=yes', '-o', f'UserKnownHostsFile={ROOT / "Interop/rock-peer/known_hosts"}',
       '-o', 'GlobalKnownHostsFile=/dev/null', 'zetta@192.168.1.94']
fixture, metadata = baseline(ROOT, a.bin, a.seconds)
remote_fixture = '.local/share/swift-srt-peer/' + fixture.name
if a.local:
    ssh = []
    remote_fixture = str(fixture)
    local_ip = server_ip = '127.0.0.1'
else:
    for path, target in [(fixture, remote_fixture), *[(ROOT / 'Interop/rock-peer' / name, '.local/share/swift-srt-peer/' + name) for name in ('peer.py', 'multiplex.py')]]:
        with path.open('rb') as source:
            subprocess.run(ssh + ['cat > ' + target], stdin=source, check=True, timeout=120)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect(('192.168.1.94', 9))
        local_ip = route.getsockname()[0]
    server_ip = '192.168.1.94'
bridge = Remote(ssh)
with (a.bin / 'srt-player').open('rb') as executable:
    binary_hash = hashlib.file_digest(executable, 'sha256').hexdigest()
rows = []
try:
    for count in range(a.start, a.maximum + 1, a.step):
        directory = work / f'{count:02d}-streams'
        directory.mkdir(parents=True, exist_ok=True)
        peers, player, samples = [], None, []
        stop_sampling = threading.Event()
        sampler = None
        row = {'streams': count, 'passed': False}
        print(f'START native playback: {count} streams, {count * 30} Mb/s, {count * 30} frames/s', flush=True)
        try:
            command = [str(a.bin / 'srt-player'), '--grid', '--benchmark-frames', metadata['nb_read_frames'], '--delay', str(a.presentation_delay_ms),
                       '--benchmark-output', str(directory / 'player.json'), '--trace', str(directory / 'timing.csv')]
            for stream in range(count):
                port = 26500 + 10 * stream
                peer = bridge.launch(['--direction', 'send', '--mode', 'listener', '--port', str(port),
                                      '--peer', local_ip, '--peer-port', str(port + 2), '--fixture', remote_fixture,
                                      '--seconds', str(metadata['seconds']), '--bitrate', str(round(fixture.stat().st_size * 8 / metadata['seconds'])),
                                      '--latency', '1000', '--encrypted', '--burst', '--linger', '6'])
                peers.append(peer)
                peer.ready()
                command += ['--url', f'srt://{server_ip}:{port}?latency=1000&passphrase=correct-horse-battery&pbkeylen=32&streamid=4k30-{stream}']
            log_path = directory / 'player.log'
            with log_path.open('w') as log:
                player = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
                def sample():
                    started = time.monotonic()
                    while not stop_sampling.is_set() and player.poll() is None:
                        values = subprocess.run(['ps', '-o', 'rss=,%cpu=', '-p', str(player.pid)], capture_output=True, text=True).stdout.split()
                        if len(values) == 2:
                            samples.append([round(time.monotonic() - started, 2), int(values[0]), float(values[1])])
                        stop_sampling.wait(1)
                sampler = threading.Thread(target=sample, daemon=True)
                sampler.start()
                deadline = time.monotonic() + 30
                while 'SRT_PLAYER_READY' not in log_path.read_text():
                    if time.monotonic() > deadline or player.poll() is not None:
                        raise RuntimeError('player failed to open all streams')
                    time.sleep(.1)
                for peer in peers:
                    peer.write('START\n')
                player.wait(timeout=metadata['seconds'] + 20)
                reference = []
                for peer in peers:
                    peer.wait(timeout=15)
                    reference.append(json.loads(peer.output().strip().splitlines()[-1]))
                (directory / 'peer.json').write_text(json.dumps(reference, indent=2) + '\n')
                native = json.loads((directory / 'player.json').read_text())
                row.update(passed=player.returncode == 0 and len(native) == count and all(x['passed'] for x in native)
                           and all(x.get('peerInputDrops', 0) == 0 and x['peerExit'] == 0 for x in reference), native=native)
        except Exception as error:
            row['error'] = str(error)
        finally:
            stop_sampling.set()
            if sampler:
                sampler.join(timeout=2)
            if player and player.poll() is None:
                player.terminate()
                try:
                    player.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    player.kill()
                    player.wait()
            for peer in peers:
                peer.stop()
        (directory / 'resources.json').write_text(json.dumps(samples) + '\n')
        row.update(peakRSSMiB=round(max((x[1] for x in samples), default=0) / 1024, 1), peakCPUPercent=max((x[2] for x in samples), default=0))
        rows.append(row)
        (work / 'ramp.json').write_text(json.dumps({'fixture': metadata, 'binarySHA256': binary_hash, 'presentationDelayMs': a.presentation_delay_ms, 'source': 'local libsrt' if a.local else 'ROCK libsrt', 'tiers': rows}, indent=2) + '\n')
        print(('PASS ' if row['passed'] else 'FAIL ') + json.dumps({k: v for k, v in row.items() if k != 'native'}), flush=True)
        if not row['passed'] and not a.continue_on_failure:
            break
finally:
    bridge.close()
print(f'evidence: {work}', flush=True)
raise SystemExit(0 if rows and all(row['passed'] for row in rows) else 1)
