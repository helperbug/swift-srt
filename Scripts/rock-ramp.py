#!/usr/bin/env python3
"""Increase real 4K30 transport concurrency by one, stopping on the first failed tier."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--control-path', required=True)
p.add_argument('--bin', type=Path, default=ROOT / '.build/release')
p.add_argument('--start', type=int, default=2)
p.add_argument('--maximum', type=int, default=32)
p.add_argument('--seconds', type=float, default=20)
p.add_argument('--direction', choices=['send', 'receive'], default='send')
p.add_argument('--work', type=Path)
a = p.parse_args()
if not 1 <= a.start <= a.maximum <= 64:
    p.error('stream bounds must be between 1 and 64')
work = a.work or Path(tempfile.mkdtemp(prefix='swift-srt-rock-ramp-'))
work.mkdir(parents=True, exist_ok=True)
rows = []
for streams in range(a.start, a.maximum + 1):
    directory = work / f'{streams:02d}-streams'
    command = [sys.executable, str(ROOT / 'Scripts/rock-interop.py'), '--control-path', a.control_path,
               '--bin', str(a.bin), '--case', f'{a.direction}-caller', '--encryption', 'aes', '--streams', str(streams),
               '--seconds', str(a.seconds), '--base-port', '25500', '--max-bandwidth', '5000000', '--work', str(directory)]
    print(f'START {streams} streams: {streams * 30} Mb/s offered', flush=True)
    with (work / f'{streams:02d}-streams.log').open('w') as log:
        result = subprocess.run(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, timeout=max(300, a.seconds + 120))
    path = directory / 'results.json'
    report = json.loads(path.read_text()) if path.exists() else {'results': []}
    cases = report['results']
    passed = result.returncode == 0 and len(cases) == streams and all(c['passed'] for c in cases)
    row = {'streams': streams, 'passed': passed, 'offeredMbps': streams * 30,
           'passedStreams': sum(c['passed'] for c in cases),
           'localSumPeakRSSMiB': round(sum(max((v[1] for v in c.get('localRSSKiB', [])), default=0) for c in cases) / 1024, 1),
           'localSumPeakCPUPercent': round(sum(max((v[1] for v in c.get('localCPUPercent', [])), default=0) for c in cases), 1),
           'remoteCPUSeconds': round(sum(c.get('actual' if a.direction == 'send' else 'expected', {}).get('peerCPUSeconds', 0) for c in cases), 2)}
    rows.append(row)
    (work / 'ramp.json').write_text(json.dumps({'direction': a.direction, 'seconds': a.seconds, 'tiers': rows}, indent=2) + '\n')
    print(('PASS ' if passed else 'FAIL ') + json.dumps(row), flush=True)
    if not passed:
        break
print(f'evidence: {work}', flush=True)
raise SystemExit(0 if rows and all(row['passed'] for row in rows) else 1)
