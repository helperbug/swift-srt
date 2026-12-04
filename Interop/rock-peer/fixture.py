"""Generate and verify the shared UHD 4K30 H.264/MPEG-TS baseline on demand."""
import json
from pathlib import Path
import subprocess

WIDTH, HEIGHT, FPS, VIDEO_BITRATE, MUX_BITRATE = 3840, 2160, 30, 25_000_000, 30_000_000

def baseline(root, binaries, seconds=6):
    frames = max(1, round(seconds * FPS))
    directory = root / '.build/rock-fixtures'
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f'clock-3840x2160-30fps-{frames}frames-v1.ts'
    if not path.exists():
        temporary = path.with_suffix('.partial.ts')
        pattern = subprocess.Popen([str(binaries / 'srt-testpattern'), '--width', str(WIDTH), '--height', str(HEIGHT),
                                    '--fps', str(FPS), '--frames', str(frames)], stdout=subprocess.PIPE)
        try:
            subprocess.run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'bgra',
                            '-s', f'{WIDTH}x{HEIGHT}', '-r', str(FPS), '-i', 'pipe:0', '-an', '-c:v', 'libx264',
                            '-preset', 'veryfast', '-threads', '4', '-pix_fmt', 'yuv420p', '-b:v', str(VIDEO_BITRATE),
                            '-minrate', str(VIDEO_BITRATE), '-maxrate', str(VIDEO_BITRATE), '-bufsize', str(VIDEO_BITRATE * 2),
                            '-x264-params', 'nal-hrd=cbr:force-cfr=1', '-g', '60', '-bf', '2', '-muxrate', str(MUX_BITRATE),
                            '-f', 'mpegts', str(temporary)], stdin=pattern.stdout, check=True)
            pattern.stdout.close()
            if pattern.wait() != 0:
                raise RuntimeError('test-pattern generation failed')
            temporary.replace(path)
        finally:
            if pattern.poll() is None:
                pattern.terminate()
                pattern.wait()
            temporary.unlink(missing_ok=True)
    probe = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-count_frames',
                                               '-show_entries', 'stream=codec_name,width,height,r_frame_rate,nb_read_frames',
                                               '-of', 'json', str(path)]))['streams'][0]
    assert (probe['width'], probe['height'], probe['r_frame_rate'], int(probe['nb_read_frames'])) == (WIDTH, HEIGHT, '30/1', frames), probe
    return path, probe | {'seconds': frames / FPS, 'videoBitrate': VIDEO_BITRATE, 'muxBitrate': MUX_BITRATE}
