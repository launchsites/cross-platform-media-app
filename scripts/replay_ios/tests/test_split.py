"""Exercise selection and pause/resume against generated local files only."""
import importlib.util
import os
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from types import SimpleNamespace

SPEC = importlib.util.spec_from_file_location("studio_replay", Path(__file__).parents[1] / "studio_replay.py")
bridge = importlib.util.module_from_spec(SPEC)
with patch.dict("sys.modules", {"yt_dlp": SimpleNamespace()}):
    SPEC.loader.exec_module(bridge)


class SplitTest(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.output = os.path.join(self.folder.name, "Replay.mp4")
        self.formats = [
            dict(format_id="137", vcodec="avc1.640028", ext="mp4", protocol="https"),
            dict(format_id="140", acodec="mp4a.40.2", ext="m4a", protocol="https"),
        ]
        self.events = []
        test = self

        class Offline:
            def __init__(self, options):
                self.opts = options

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def extract_info(self, name, download):
                test.assertEqual(name, 'local fixture')
                if download:
                    file = Path(self.opts["outtmpl"])
                    if not file.exists():
                        file.write_bytes(b"fixture")
                        test.events.append(self.opts["format"])
                return dict(id='fixture', release_timestamp=1517948111, timestamp=1517950984,
                            requested_formats=test.formats)

        bridge.yt_dlp.YoutubeDL = Offline

    def collect(self, callback=lambda event: None):
        return bridge.youtube_tracks("local fixture", self.output, {}, callback)

    def test_twitch_pause_between_join_and_publish(self):
        path = Path(self.output)
        segment = b'G' + bytes(187)
        path.write_bytes(segment * 3)
        temp = Path(self.output + '.joining-twitch.mp4')
        temp.write_bytes(b'old partial')
        def join(source, dest, report):
            self.assertFalse(Path(dest).exists())
            Path(dest).write_bytes(b'1234ftypisom')
        def stop(count, total, eta):
            self.assertEqual(total, -2)
            if count == 1000:
                raise InterruptedError()
        with patch.dict("sys.modules", {"studio_ts": SimpleNamespace(remux=join)}):
            with self.assertRaises(InterruptedError):
                bridge.finish_twitch(self.output, stop)
            self.assertFalse(temp.exists())
            self.assertEqual(path.read_bytes(), segment * 3)
            bridge.finish_twitch(self.output, lambda *_: None)
            bridge.finish_twitch(self.output, self.fail)
            self.assertEqual(path.read_bytes(), b'1234ftypisom')

    def test_twitch_unexpected_format_stays_untouched(self):
        path = Path(self.output)
        path.write_bytes(b'bad stream')
        with self.assertRaises(ValueError):
            bridge.finish_twitch(self.output, self.fail)
        self.assertEqual(path.read_bytes(), b'bad stream')

    def test_only_empty_indexed_dash_track_is_normalized(self):
        def number(n):
            return struct.pack('>I', n)
        def box(name, data):
            return number(len(data) + 8) + name + data
        def track(sample_count):
            stbl = box(b'stbl', box(b'stsz', bytes(8) + number(sample_count))
                       + box(b'stts', bytes(8)))
            media = box(b'mdhd', bytes(12) + number(60) + number(120) + bytes(4))
            movie = box(b'mvex', box(b'trex', bytes(24))) + box(
                b'trak', box(b'mdia', media + box(b'minf', stbl)))
            data = box(b'moof', bytes(8)) + box(b'mdat', bytes(64))
            index = box(b'sidx', bytes(8) + number(60) + bytes(8) + number(1)
                        + number(len(data)) + number(120) + bytes(4))
            return box(b'ftyp', b'iso6') + box(b'moov', movie) + index + data

        data = track(0)
        expected = data.index(b'mdhd') + 20
        self.assertEqual(bridge.fragment_duration_offset(data, len(data)), expected)
        for invalid in (data[:-1], data + b'X', track(1), data[:40]):
            self.assertIsNone(bridge.fragment_duration_offset(invalid, len(invalid)))
        path = Path(self.output)
        path.write_bytes(data)
        bridge.prepare_fragmented_track(path)
        bridge.prepare_fragmented_track(path)
        self.assertEqual(path.read_bytes(), data[:expected] + bytes(4) + data[expected+4:])

    def test_retry(self):
        def stop_after_video(_):
            if self.events:
                raise InterruptedError()

        with self.assertRaises(InterruptedError):
            self.collect(stop_after_video)
        self.assertEqual(self.events, ["137"])
        stamp, video, audio = self.collect()
        self.assertEqual(self.events, ["137", "140"])
        self.assertEqual(stamp, 1517948111)
        self.assertTrue(Path(video).exists() and Path(audio).exists())

    def test_unsupported_pair(self):
        self.formats[1]['acodec'] = 'opus'
        self.assertEqual(self.collect(), -3)
        self.assertEqual(self.events, [])

    def test_combined(self):
        self.formats.clear()
        self.assertIsNone(self.collect())
        self.assertEqual(self.events, [])


if __name__ == "__main__":
    unittest.main()
