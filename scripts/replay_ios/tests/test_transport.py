"""Offline MPEG-TS remux tests. Only the test harness uses FFmpeg."""
import importlib.util
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("studio_ts", Path(__file__).parents[1] / "studio_ts.py")
transport = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(transport)


class TransportTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name) / 'source.ts'
        self.output = Path(temp.name) / 'replay.mp4'

    def test_preserves_source_and_existing_output(self):
        self.source.write_bytes(b'not media')
        self.output.write_bytes(b'keep')
        with self.assertRaises(FileExistsError):
            transport.remux(self.source, self.output, self.fail)
        self.assertEqual(self.output.read_bytes(), b'keep')
        self.output.unlink()
        for data in (b'', b'incomplete', bytes(188), b'\x47\x1f\xff\x10' + bytes(184)):
            self.source.write_bytes(data)
            with self.assertRaises(ValueError):
                transport.remux(self.source, self.output, lambda _: None)
            self.assertFalse(self.output.exists())
            self.assertEqual(self.source.read_bytes(), data)

    def test_symlink_input_rejected(self):
        self.source.symlink_to(self.output)
        self.output.write_bytes(b'private')
        with self.assertRaises(OSError):
            transport.remux(self.source, self.source.with_suffix('.tmp'), self.fail)
        self.assertEqual(self.output.read_bytes(), b'private')

    def test_profile_change_points_to_new_description_only_at_keyframe(self):
        track = transport._Track(True)
        data = io.BytesIO()
        start = bytes.fromhex('00000001')
        key = start + bytes.fromhex('6580')
        # Minimal generated NAL prefixes, used only for sample table bookkeeping.
        config = start + bytes.fromhex('674d00') + start + bytes.fromhex('6880')
        changed = start + bytes.fromhex('676400') + start + bytes.fromhex('6880')
        track.h264(data, transport._WRAP - 3000, 0, config + key)
        track.h264(data, 0, 0, key)
        track.h264(data, 3000, 0, changed + key)
        track.h264(data, 6000, 0, config + key)
        self.assertEqual(list(track.chunks), [1, 1, 1, 3, 1, 2, 4, 1, 1])
        self.assertEqual(list(track.times), [3, 3000])
        with self.assertRaises(ValueError):
            track.h264(data, 9000, 0, changed + start + bytes.fromhex('4180'))

    @unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'), 'FFmpeg required')
    def test_b_frames_timing_pause_and_corruption(self):
        subprocess.run([
            'ffmpeg', '-v', 'error', '-nostdin',
            '-f', 'lavfi', '-i', 'testsrc2=s=160x90:r=30:d=3',
            '-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=stereo:d=3',
            '-c:v', 'libx264', '-threads', '1', '-bf', '3', '-g', '30',
            '-c:a', 'aac', '-f', 'mpegts', self.source,
        ], check=True)
        data = self.source.read_bytes()

        class Pause(BaseException):
            pass

        def cancel(_):
            raise Pause

        with self.assertRaises(Pause):
            transport.remux(self.source, self.output, cancel)
        self.assertFalse(self.output.exists())
        self.assertEqual(self.source.read_bytes(), data)
        events = []
        transport.remux(self.source, self.output, events.append)
        self.assertEqual(events[-1], dict(downloaded_bytes=len(data), total_bytes=len(data)))
        media = self.output.read_bytes()
        self.assertLess(media.index(b'moov'), media.index(b'mdat'))

        def hashes(file):
            return subprocess.check_output([
                'ffmpeg', '-v', 'error', '-nostdin', '-xerror', '-i', file,
                '-map', '0:v', '-map', '0:a', '-fps_mode', 'passthrough',
                '-f', 'streamhash', '-hash', 'sha256', '-',
            ])

        def delay(file):
            streams = json.loads(subprocess.check_output([
                'ffprobe', '-v', 'error', '-show_entries', 'stream=codec_name,start_time',
                '-of', 'json', file,
            ]))['streams']
            starts = {s['codec_name']: float(s['start_time']) for s in streams}
            return starts['h264'] - starts['aac']

        self.assertEqual(hashes(self.source), hashes(self.output))
        self.assertAlmostEqual(delay(self.source), delay(self.output), delta=0.0001)
        self.output.unlink()
        # Remove a complete transport packet mid-video, keeping packet alignment.
        pos = next(i for i in range(188 * 8, len(data), 188)
                   if (int.from_bytes(data[i+1:i+3], 'big') & 8191) == 256)
        self.source.write_bytes(data[:pos] + data[pos+188:])
        with self.assertRaises(ValueError):
            transport.remux(self.source, self.output, lambda _: None)
        self.assertFalse(self.output.exists())


if __name__ == '__main__':
    unittest.main()
