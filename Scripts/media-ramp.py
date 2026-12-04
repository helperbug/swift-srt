#!/usr/bin/env python3
"""Isolate 4K30 native media capacity from local SRT source CPU and network cost."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'Interop/rock-peer'))
from fixture import baseline
p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--bin', type=Path, default=ROOT / '.build/release')
p.add_argument('--start', type=int, default=2)
p.add_argument('--maximum', type=int, default=64)
p.add_argument('--step', type=int, default=1)
p.add_argument('--seconds', type=float, default=20)
p.add_argument('--delay-ms', type=int, default=500)
p.add_argument('--continue-on-failure', action='store_true')
p.add_argument('--work', type=Path)
a = p.parse_args()
if not 1 <= a.start <= a.maximum <= 128 or not 1 <= a.step <= 16 or not 4 <= a.seconds <= 3600 or not 0 <= a.delay_ms <= 2000:
    p.error('invalid stream count, duration or delay')
work = a.work or Path(tempfile.mkdtemp(prefix='swift-srt-media-ramp-'))
work.mkdir(parents=True, exist_ok=True)
fixture, metadata = baseline(ROOT, a.bin, a.seconds)
with (a.bin / 'srt-media-benchmark').open('rb') as executable:
    binary_hash = hashlib.file_digest(executable, 'sha256').hexdigest()
rows = []
for streams in range(a.start, a.maximum + 1, a.step):
    directory = work / f'{streams:03d}-streams'
    directory.mkdir(parents=True, exist_ok=True)
    print(f'START direct media: {streams} streams, {streams * 30} frames/s', flush=True)
    samples = []
    stopped = threading.Event()
    command = [str(a.bin / 'srt-media-benchmark'), '--fixture', str(fixture), '--streams', str(streams),
               '--delay-ms', str(a.delay_ms), '--output', str(directory / 'media.json')]
    with (directory / 'media.log').open('w') as log:
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
        def sample():
            started = time.monotonic()
            while not stopped.is_set() and process.poll() is None:
                values = subprocess.run(['ps', '-o', 'rss=,%cpu=', '-p', str(process.pid)], capture_output=True, text=True).stdout.split()
                if len(values) == 2:
                    samples.append([round(time.monotonic() - started, 2), int(values[0]), float(values[1])])
                stopped.wait(1)
        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        try:
            process.wait(timeout=a.seconds + 40)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=5)
        finally:
            stopped.set()
            sampler.join(timeout=2)
    path = directory / 'media.json'
    native = json.loads(path.read_text()) if path.exists() else []
    passed = process.returncode == 0 and len(native) == streams and all(n['passed'] for n in native)
    row = {'streams': streams, 'passed': passed, 'peakRSSMiB': round(max((s[1] for s in samples), default=0) / 1024, 1),
           'peakCPUPercent': max((s[2] for s in samples), default=0), 'native': native}
    rows.append(row)
    (directory / 'resources.json').write_text(json.dumps(samples) + '\n')
    (work / 'ramp.json').write_text(json.dumps({'fixture': metadata, 'presentationDelayMs': a.delay_ms,
                                             'binarySHA256': binary_hash, 'source': 'direct shared compressed access units', 'tiers': rows}, indent=2) + '\n')
    print(('PASS ' if passed else 'FAIL ') + json.dumps({k: v for k, v in row.items() if k != 'native'}), flush=True)
    if not passed and not a.continue_on_failure:
        break
print(f'evidence: {work}', flush=True)
raise SystemExit(0 if rows and all(r['passed'] for r in rows) else 1)
