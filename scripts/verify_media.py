#!/usr/bin/env python3
"""Controlled FFmpeg segment/reconstruction test; no target-hardware claims.

Requires the distribution's FFmpeg/ffprobe. Uses temporary synthetic media and
leaves no recordings in the repository. JSON results are suitable for CI logs.
"""
import argparse
import array
import hashlib
import json
import math
import pathlib
import subprocess
import tempfile


def run(*args, binary=False):
    result = subprocess.run(args, check=True, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE)
    return result.stdout if binary else result.stdout.decode()


def probe(path):
    return json.loads(run('ffprobe', '-v', 'error', '-show_streams',
                          '-show_format', '-of', 'json', str(path)))


def video_hashes(path):
    lines = run('ffmpeg', '-nostdin', '-v', 'error', '-i', str(path),
                '-map', '0:v:0', '-f', 'framemd5', '-').splitlines()
    return [line.split(',')[-1].strip() for line in lines
            if line and not line.startswith('#')]


def packets(path):
    return json.loads(run('ffprobe', '-v', 'error', '-show_packets',
                          '-show_entries', 'packet=stream_index,pts_time,duration_time',
                          '-of', 'json', str(path)))['packets']


def timing_gaps(path):
    grouped = {}
    for packet in packets(path):
        if 'pts_time' not in packet or 'duration_time' not in packet:
            continue
        grouped.setdefault(packet['stream_index'], []).append(
            (float(packet['pts_time']), float(packet['duration_time'])))
    result = {}
    for stream, values in grouped.items():
        values.sort()
        errors = [b[0] - (a[0] + a[1]) for a, b in zip(values, values[1:])]
        result[str(stream)] = {
            'largestGapMs': max([0] + errors) * 1000,
            'largestOverlapMs': -min([0] + errors) * 1000,
        }
    return result


def audio_samples(path):
    data = run('ffmpeg', '-nostdin', '-v', 'error', '-i', str(path),
               '-map', '0:a:0', '-ac', '1', '-ar', '48000', '-f', 's16le', '-', binary=True)
    values = array.array('h')
    values.frombytes(data)
    return values


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=pathlib.Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='studio-media-fixture-') as name:
        folder = pathlib.Path(name)
        original = folder / 'reference.mp4'
        run('ffmpeg', '-nostdin', '-v', 'error', '-f', 'lavfi', '-i',
            'testsrc2=size=320x180:rate=30:duration=8', '-f', 'lavfi', '-i',
            'sine=frequency=997:sample_rate=48000:duration=8',
            '-c:v', 'libx264', '-threads', '1', '-preset', 'ultrafast',
            '-g', '60', '-keyint_min', '60', '-sc_threshold', '0', '-bf', '0',
            '-c:a', 'aac', '-b:a', '128k', '-movflags', '+faststart', str(original))
        run('ffmpeg', '-nostdin', '-v', 'error', '-i', str(original), '-map', '0',
            '-c', 'copy', '-f', 'segment', '-segment_time', '2', '-reset_timestamps', '1',
            str(folder / 'part%03d.mp4'))
        parts = sorted(folder.glob('part*.mp4'))
        assert len(parts) == 4, len(parts)
        concat = folder / 'parts.ffconcat'
        concat.write_text('ffconcat version 1.0\n' + ''.join(
            f"file '{part.name}'\n" for part in parts))
        joined = folder / 'joined.mp4'
        run('ffmpeg', '-nostdin', '-v', 'error', '-f', 'concat', '-safe', '1',
            '-i', str(concat), '-map', '0', '-c', 'copy', '-movflags', '+faststart', str(joined))
        for part in parts + [joined]:
            run('ffmpeg', '-nostdin', '-v', 'error', '-xerror', '-err_detect',
                'explode', '-i', str(part), '-map', '0', '-f', 'null', '-')
        before = video_hashes(original)
        after = video_hashes(joined)
        assert len(before) == 240 and before == after, 'Missing, changed or duplicated video frames'
        source_audio = audio_samples(original)
        result_audio = audio_samples(joined)
        gaps = timing_gaps(joined)
        # The AAC packet grid is 1024/48000 seconds. We measure and report any
        # muxer gap instead of declaring sample-accurate boundary continuity.
        max_gap = max(value['largestGapMs'] for value in gaps.values())
        assert max_gap <= 1024/48 + 0.1, gaps
        report = {
            'fixture': '8s 320x180p30 H264 / 48kHz AAC; 4 keyframe-aligned parts',
            'ffmpeg': run('ffmpeg', '-version').splitlines()[0],
            'segments': len(parts), 'referenceFrames': len(before),
            'reconstructedFrames': len(after), 'decodedVideoFramesIdentical': True,
            'referenceAudioSamples': len(source_audio),
            'reconstructedAudioSamples': len(result_audio),
            'audioSampleDelta': len(result_audio)-len(source_audio),
            'packetTiming': gaps,
            'independentPartDecodePassed': True,
            'claim': 'Synthetic fixture only. AAC container duration and packet-grid effects are measured; physical capture, sample-exact joining, 2h stability and editor compatibility remain unverified.',
        }
        text = json.dumps(report, indent=2)
        print(text)
        if args.output:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(text + '\n')


if __name__ == '__main__':
    main()
