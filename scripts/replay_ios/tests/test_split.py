"""Exercise selection and pause/resume against generated local files only."""
import importlib.util
import os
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
