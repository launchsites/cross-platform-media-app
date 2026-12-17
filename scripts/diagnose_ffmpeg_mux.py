#!/usr/bin/env python3
"""Generated-only host FFmpeg mux diagnostic, not an application qualification.

Reconstructs the reference half of clock_correction_test and runs its current
one-audio export mux, including the production explicit two-loop AAC coder.
It preserves inputs/artifacts and separately observes native exit and pipe EOF.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
import threading
import time


SAFE = ['-protocol_whitelist', 'file,pipe', '-format_whitelist', 'mov,matroska,webm,wav']
ACTIVE = None
CAPTURE_LIMIT = 65536
FIXTURE_LIMIT = 64 * 1024 * 1024
SOURCE_ARGUMENTS_SHA256 = '1e87ca7aa2d74e0a41d5c314cc7a4bd9b1959414a72e71e3f50939ac1f2e7692'


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(131072), b''):
            value.update(chunk)
    return value.hexdigest()


def interrupted(number, _frame):
    if ACTIVE is not None and ACTIVE.poll() is None:
        ACTIVE.kill()
        ACTIVE.wait(timeout=5)
    raise SystemExit(128 + number)


class Capture:
    def __init__(self, stream):
        self.stream = stream
        self.data = bytearray()
        self.total = 0
        self.eof = False
        self.error = None
        self.thread = threading.Thread(target=self.drain, daemon=True)
        self.thread.start()

    def drain(self):
        try:
            while True:
                block = self.stream.read(4096)
                if not block:
                    self.eof = True
                    break
                self.total += len(block)
                keep = min(len(block), CAPTURE_LIMIT - len(self.data))
                self.data.extend(block[:keep])
        except BaseException as error:
            self.error = type(error).__name__

    def snapshot(self, root):
        return {'eof': self.eof, 'error': self.error, 'bytesObserved': self.total,
                'truncated': self.total > CAPTURE_LIMIT,
                'text': self.data.decode('utf-8', errors='replace').replace(str(root), '$FIXTURE')}


def run(command, *, stage, deadline, root, records):
    global ACTIVE
    row = {'stage': stage, 'command': [x.replace(str(root), '$FIXTURE') for x in command],
           'deadlineSeconds': deadline, 'nativeExitCodeBeforeCancellation': None,
           'nativeStateBeforeCancellation': None, 'timedOut': False, 'budgetExceeded': False}
    if stage == 'exact-last-reference-mux':
        normalized = ['FIXTURE:' + Path(x).name if x.startswith(str(root) + os.sep) else x
                      for x in command[1:]]
        actual = hashlib.sha256(json.dumps(normalized, separators=(',', ':')).encode()).hexdigest()
        if actual != SOURCE_ARGUMENTS_SHA256:
            raise RuntimeError('Mux arguments differ from the current production reference recipe.')
        row['sourceArgumentsSHA256'] = actual
    records.append(row)
    started = time.monotonic()
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, cwd=root, close_fds=True)
    ACTIVE = child
    row['pid'] = child.pid
    captures = []
    try:
        stdout = Capture(child.stdout)
        captures.append(stdout)
        stderr = Capture(child.stderr)
        captures.append(stderr)
        while child.poll() is None:
            elapsed = time.monotonic() - started
            # Only this fresh fixture's generated regular files are inspected.
            total = sum(p.stat().st_size for p in root.iterdir() if p.is_file())
            if total > FIXTURE_LIMIT or shutil.disk_usage(root).free < 16 * 1024 * 1024:
                row['budgetExceeded'] = True
                break
            if elapsed >= deadline:
                row['timedOut'] = True
                break
            try:
                child.wait(timeout=min(.1, max(.001, deadline - elapsed)))
            except subprocess.TimeoutExpired:
                pass
        # Observe the actual child's state BEFORE any kill or pipe wait. A
        # missing next START in the Dart trace alone cannot establish this.
        before_cancel = child.poll()
        row['nativeExitCodeBeforeCancellation'] = before_cancel
        row['nativeStateBeforeCancellation'] = 'running' if before_cancel is None else 'exited'
        row['nativeObservationReason'] = ('deadline' if row['timedOut'] else
                                          'resource-budget' if row['budgetExceeded'] else 'native-exit')
        if before_cancel is None:
            child.kill()
        row['exitCode'] = child.wait(timeout=5)
        row['nativeReaped'] = True
        row['nativeWaitSeconds'] = time.monotonic() - started
        pipe_deadline = time.monotonic() + 5
        for capture in (stdout, stderr):
            capture.thread.join(timeout=max(0, pipe_deadline - time.monotonic()))
        row['stdout'] = stdout.snapshot(root)
        row['stderr'] = stderr.snapshot(root)
        row['pipeEOFTimedOut'] = not (stdout.eof and stderr.eof)
        row['elapsedSeconds'] = time.monotonic() - started
        print(json.dumps({key: row[key] for key in
                          ['stage', 'nativeStateBeforeCancellation', 'exitCode', 'timedOut',
                           'pipeEOFTimedOut', 'elapsedSeconds']}), flush=True)
        if (row['exitCode'] != 0 or row['timedOut'] or row['budgetExceeded']
                or row['pipeEOFTimedOut'] or stdout.error or stderr.error
                or stdout.total > CAPTURE_LIMIT or stderr.total > CAPTURE_LIMIT):
            raise RuntimeError('Bounded command failed: ' + stage)
        return row
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=5)
        ACTIVE = None
        # EOF joins are bounded. Do not block on closing a buffered reader lock
        # if a hypothetical inherited writer keeps a pipe open after native exit.
        for capture in captures:
            if not capture.thread.is_alive():
                capture.stream.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-directory', required=True,
                        help='Fresh generated-only evidence directory; existing paths refused.')
    args = parser.parse_args()
    os.umask(0o077)
    requested = Path(args.output_directory).absolute()
    parent = requested.parent.resolve(strict=True)
    root = parent / requested.name
    if requested.exists() or requested.is_symlink():
        raise RuntimeError('Evidence directory must be new.')
    root.mkdir(mode=0o700)
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, interrupted)
    receipt = {'schemaVersion': 1, 'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
               'passed': False, 'scope': 'Standalone generated96s reference mux; not app/clock/physical qualification',
               'sourceRecipe': 'Current clock fixture reference export; explicit two-loop AAC',
               'historicalDefaultSourceTrace': 'run49794484910/job153410248717, fifteenth export START',
               'historicalDefaultSourceLogSHA256': '732ca2e1cc0f4b436890aa7349c17a3c173d7f15ca33ef21465c5cb9a44b6db3',
               'sourceArgumentsSHA256': SOURCE_ARGUMENTS_SHA256,
               'commands': [], 'inputsUnchanged': False}
    try:
        if shutil.disk_usage(root).free < 64 * 1024 * 1024:
            raise RuntimeError('Generated fixture needs at least64MiB free.')
        tools = {}
        for name in ('ffmpeg', 'ffprobe'):
            found = shutil.which(name)
            if found is None:
                raise RuntimeError('Required host tool unavailable: ' + name)
            tools[name] = str(Path(found).resolve(strict=True))
        receipt['tools'] = {key: {'path': value, 'sha256': digest(Path(value))}
                            for key, value in tools.items()}

        def command(tool, arguments, stage, deadline=10):
            return run([tools[tool], *arguments], stage=stage, deadline=deadline,
                       root=root, records=receipt['commands'])

        for tool in tools:
            version = command(tool, ['-version'], tool + '-version', 5)
            receipt['tools'][tool]['version'] = version['stdout']['text'].splitlines()[0]
        reference = root / 'reference.mp4'
        command('ffmpeg', [
            '-nostdin', '-v', 'error', '-n', '-f', 'lavfi', '-i',
            'color=c=black:s=64x64:r=30:d=96', '-f', 'lavfi', '-i',
            r'aevalsrc=if(between(t\,2\,2.08)+between(t\,92\,92.08)\,0.8*sin(2*PI*997*t)\,0):s=48000:d=96',
            '-vf', "drawbox=x=0:y=0:w=64:h=64:color=white:t=fill:enable='between(t,2,2.1)+between(t,92,92.1)'",
            '-c:v', 'libx264', '-threads', '1', '-preset', 'ultrafast',
            '-g', '60', '-bf', '0', '-c:a', 'aac', '-shortest', str(reference)
        ], 'generate-exact-reference', 15)
        concat = root / '.concat-0.txt'
        escaped = reference.as_posix().replace("'", "'\\''")
        with concat.open('x') as stream:
            stream.write("file '" + escaped + "'\n")
        joined, video = root / '.joined-0.mp4', root / '.video-0.mp4'
        command('ffmpeg', [
            '-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n', '-f', 'concat',
            '-safe', '0', '-protocol_whitelist', 'file,pipe', '-format_whitelist',
            'concat,mov,matroska,webm', '-i', str(concat), '-map', '0:v:0', '-an',
            '-c:v', 'copy', '-bsf:v', 'setts=pts=PTS-STARTPTS:dts=DTS-STARTPTS',
            '-avoid_negative_ts', 'disabled', '-movflags', '+faststart', str(joined)
        ], 'normalize-video-copy')
        joined.rename(video)
        pcm = root / 'reference.pcm'
        command('ffmpeg', [
            '-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n', '-copyts',
            *SAFE, '-i', str(reference), '-map', '0:a:0', '-vn', '-af',
            'asetpts=PTS-(0.000000000)/TB,aresample=48000:async=1:first_pts=0:min_hard_comp=0.000020833333:max_soft_comp=0,atrim=end_sample=4608000',
            '-ac', '1', '-ar', '48000', '-c:a', 'pcm_s16le', '-f', 's16le', str(pcm)
        ], 'extract-exact-reference-pcm')
        if pcm.stat().st_size != 4608000 * 2:
            raise RuntimeError('Reference PCM did not reach exact96s sample count.')
        audio = root / '01 Reference 1 Audio 1.wav'
        header = struct.pack('<4sI4s4sIHHIIHH4sI', b'RIFF', 36 + pcm.stat().st_size,
                             b'WAVE', b'fmt ', 16, 1, 1, 48000, 96000, 2, 16,
                             b'data', pcm.stat().st_size)
        with audio.open('xb') as destination, pcm.open('rb') as source:
            destination.write(header)
            shutil.copyfileobj(source, destination, length=131072)
        inputs = {p.name: digest(p) for p in (reference, video, pcm, audio)}
        receipt['inputSHA256'] = inputs
        output = root / '01 Reference Gameplay.mp4'
        command('ffmpeg', [
            '-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n',
            *SAFE, '-i', str(video), *SAFE, '-i', str(audio),
            '-map', '0:v:0', '-map', '1:a:0', '-c:v', 'copy', '-c:a', 'aac',
            '-aac_coder:a:0', 'twoloop', '-b:a', '192k', '-movflags', '+faststart', '-disposition:a:0', 'default', str(output)
        ], 'exact-last-reference-mux', 20)
        command('ffmpeg', [
            '-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-err_detect', 'explode',
            '-threads', '1', '-filter_threads', '1', *SAFE, '-i', str(output),
            '-map', '0', '-f', 'null', '-'
        ], 'full-decode-muxed-output')
        probe = command('ffprobe', [
            '-v', 'error', *SAFE, '-show_streams', '-show_format', '-of', 'json', str(output)
        ], 'inspect-muxed-output')
        info = json.loads(probe['stdout']['text'])
        if len(info['streams']) != 2 or {x['codec_type'] for x in info['streams']} != {'video', 'audio'}:
            raise RuntimeError('Expected actual audio and video streams.')
        if abs(float(info['format']['duration']) - 96) > .05:
            raise RuntimeError('Muxed duration does not match96s fixture.')
        receipt['output'] = {'bytes': output.stat().st_size, 'sha256': digest(output),
                             'durationSeconds': float(info['format']['duration']), 'fullDecodePassed': True}
        receipt['passed'] = True
    except BaseException as error:
        receipt['failureType'] = type(error).__name__
        receipt['failure'] = str(error).replace(str(root), '$FIXTURE')
    finally:
        if 'inputs' in locals():
            receipt['inputsUnchanged'] = all((root / name).exists() and digest(root / name) == value
                                              for name, value in inputs.items())
            receipt['passed'] = receipt['passed'] and receipt['inputsUnchanged']
        receipt['selfSHA256'] = digest(Path(__file__).resolve())
        receipt['generatedFiles'] = [{'name': p.name, 'bytes': p.stat().st_size, 'sha256': digest(p)}
                                     for p in root.iterdir() if p.is_file()]
        receipt['cleanup'] = {'ownedChildStillRunning': ACTIVE is not None and ACTIVE.poll() is None,
                              'fixturesPreserved': True, 'noUserOriginalsAccessed': True}
        (root / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
        print(json.dumps({'passed': receipt['passed'], 'evidenceDirectoryName': root.name,
                          'receiptFile': 'receipt.json'}), flush=True)
    return 0 if receipt['passed'] else 1


if __name__ == '__main__':
    sys.exit(main())
