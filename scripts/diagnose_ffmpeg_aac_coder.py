#!/usr/bin/env python3
"""Generated-only FFmpeg9.1 AAC coder comparison; no application qualification.

Same 96s reference/video/PCM inputs, exact mux argv except optional AAC coder.
No originals, devices, services, accounts, network, Flutter or native app build.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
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
SOURCE_ARGUMENTS_SHA256 = '2d0cfc5b65cfcfb7dc1b09f06fbac46a998bdb7db4717ee1e4a1e98d16901151'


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
    if stage.startswith('variant-') and stage.endswith('-mux'):
        normalized = ['FIXTURE:' + Path(x).name if x.startswith(str(root) + os.sep) else x
                      for x in command[1:]]
        coder = stage[len('variant-'):-len('-mux')]
        if coder == 'baseline':
            if '-aac_coder:a:0' in normalized:
                raise RuntimeError('Unexpected baseline coder option.')
        else:
            if coder not in ('twoloop', 'fast') or normalized.count('-aac_coder:a:0') != 1:
                raise RuntimeError('Unexpected coder variant.')
            index = normalized.index('-aac_coder:a:0')
            if normalized[index + 1] != coder:
                raise RuntimeError('Coder value differs from variant label.')
            normalized[index:index + 2] = []
        actual = hashlib.sha256(json.dumps(normalized, separators=(',', ':')).encode()).hexdigest()
        if actual != SOURCE_ARGUMENTS_SHA256:
            raise RuntimeError('Mux arguments differ from the actual fifteenth CI START.')
        row['sourceArgumentsSHA256'] = actual
        row['onlyExplicitCoderDifferenceVerified'] = True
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



def inspect_result(command, root, output, variant):
    command('ffmpeg', ['-nostdin', '-hide_banner', '-v', 'error', '-xerror',
        '-err_detect', 'explode', '-threads', '1', '-filter_threads', '1', *SAFE,
        '-i', str(output), '-map', '0', '-f', 'null', '-'], variant + '-full-decode', 10)
    probe = command('ffprobe', ['-v', 'error', *SAFE, '-count_packets', '-count_frames',
        '-show_streams', '-show_format', '-of', 'json', str(output)], variant + '-inspect', 10)
    info = json.loads(probe['stdout']['text'])
    streams = info['streams']
    if len(streams) != 2 or {x['codec_type'] for x in streams} != {'video', 'audio'}:
        raise RuntimeError('Expected one actual video and one actual audio stream.')
    video = next(x for x in streams if x['codec_type'] == 'video')
    audio = next(x for x in streams if x['codec_type'] == 'audio')
    if (video['codec_name'] != 'h264' or video['width'] != 64 or video['height'] != 64
            or int(video['nb_read_frames']) != 2880 or int(video['nb_read_packets']) != 2880
            or audio['codec_name'] != 'aac' or int(audio['sample_rate']) != 48000
            or audio['channels'] != 1 or int(audio['nb_read_packets']) < 1
            or int(audio['nb_read_frames']) < 1
            or abs(float(info['format']['duration']) - 96) > .05):
        raise RuntimeError('Decoded reference stream identity/count/duration differs.')
    # Video duration cannot prove audio completeness. Decode the selected AAC
    # to owned mono s16le without resampling and require all 4,608,000 samples.
    decoded_audio = root / (variant + '-decoded-audio.pcm')
    command('ffmpeg', ['-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n',
        '-err_detect', 'explode', *SAFE, '-i', str(output), '-map', '0:a:0', '-vn',
        '-c:a', 'pcm_s16le', '-f', 's16le', str(decoded_audio)], variant + '-audio-length', 10)
    if decoded_audio.stat().st_size != 4608000 * 2:
        raise RuntimeError('Decoded AAC sample count differs from exact 96s PCM input.')
    return {'bytes': output.stat().st_size, 'sha256': digest(output),
            'durationSeconds': float(info['format']['duration']), 'fullDecodePassed': True,
            'videoDecodedFrames': 2880, 'videoPacketCount': 2880,
            'audioPacketCount': int(audio['nb_read_packets']),
            'audioDecodedFrames': int(audio['nb_read_frames']), 'audioDecodedSamples': 4608000,
            'audioDecodedPCMBytes': decoded_audio.stat().st_size,
            'audioDecodedPCMSHA256': digest(decoded_audio), 'audioSampleRate': 48000,
            'audioChannels': 1}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-directory', required=True)
    args = parser.parse_args()
    os.umask(0o077)
    requested = Path(args.output_directory).absolute()
    parent = requested.parent.resolve(strict=True)
    root = parent / requested.name
    if requested.exists() or requested.is_symlink():
        raise RuntimeError('Fresh generated evidence directory required.')
    root.mkdir(mode=0o700)
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, interrupted)
    receipt = {'schemaVersion': 1, 'createdUtc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'kind': 'generated-only-FFmpeg9.1-AAC-coder-comparison', 'diagnosticCompleted': False,
        'scope': 'Same 96s generated reference mux only; not app/500ppm/iPad qualification',
        'sourceArgumentsSHA256': SOURCE_ARGUMENTS_SHA256, 'requiredVersion': '9.1',
        'commands': [], 'variants': [], 'inputsUnchanged': False,
        'full500ppmClockCorrectionTestPerformed': False, 'physicalOrApplicationReadinessClaimed': False}
    inputs = None
    try:
        if shutil.disk_usage(root).free < 128 * 1024 * 1024:
            raise RuntimeError('Need 128MiB generated-fixture headroom.')
        tools = {}
        for name in ('ffmpeg', 'ffprobe'):
            found = shutil.which(name)
            if found is None:
                raise RuntimeError('Required tool unavailable: ' + name)
            tools[name] = str(Path(found).resolve(strict=True))
        receipt['tools'] = {key: {'path': value, 'sha256': digest(Path(value))} for key, value in tools.items()}
        def command(tool, arguments, stage, deadline=10):
            return run([tools[tool], *arguments], stage=stage, deadline=deadline,
                       root=root, records=receipt['commands'])
        for tool in tools:
            version = command(tool, ['-version'], tool + '-version', 5)
            line = version['stdout']['text'].splitlines()[0]
            receipt['tools'][tool]['version'] = line
            if not re.match(r'^' + tool + r' version 9\.1(?:[-\s]|$)', line):
                receipt['versionMismatch'] = True
                raise RuntimeError('Explicit required 9.1 version mismatch: ' + tool)
        reference = root / 'reference.mp4'
        command('ffmpeg', ['-nostdin', '-v', 'error', '-n', '-f', 'lavfi', '-i',
            'color=c=black:s=64x64:r=30:d=96', '-f', 'lavfi', '-i',
            r'aevalsrc=if(between(t\,2\,2.08)+between(t\,92\,92.08)\,0.8*sin(2*PI*997*t)\,0):s=48000:d=96',
            '-vf', "drawbox=x=0:y=0:w=64:h=64:color=white:t=fill:enable='between(t,2,2.1)+between(t,92,92.1)'",
            '-c:v', 'libx264', '-threads', '1', '-preset', 'ultrafast', '-g', '60', '-bf', '0',
            '-c:a', 'aac', '-shortest', str(reference)], 'generate-exact-reference', 15)
        concat = root / '.concat-0.txt'
        with concat.open('x') as stream:
            stream.write("file '" + reference.as_posix().replace("'", "'\\''") + "'\n")
        joined, video = root / '.joined-0.mp4', root / '.video-0.mp4'
        command('ffmpeg', ['-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n',
            '-f', 'concat', '-safe', '0', '-protocol_whitelist', 'file,pipe',
            '-format_whitelist', 'concat,mov,matroska,webm', '-i', str(concat),
            '-map', '0:v:0', '-an', '-c:v', 'copy', '-bsf:v', 'setts=pts=PTS-STARTPTS:dts=DTS-STARTPTS',
            '-avoid_negative_ts', 'disabled', '-movflags', '+faststart', str(joined)], 'normalize-video-copy')
        joined.rename(video)
        pcm = root / 'reference.pcm'
        command('ffmpeg', ['-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n', '-copyts',
            *SAFE, '-i', str(reference), '-map', '0:a:0', '-vn', '-af',
            'asetpts=PTS-(0.000000000)/TB,aresample=48000:async=1:first_pts=0:min_hard_comp=0.000020833333:max_soft_comp=0,atrim=end_sample=4608000',
            '-ac', '1', '-ar', '48000', '-c:a', 'pcm_s16le', '-f', 's16le', str(pcm)], 'extract-exact-reference-pcm')
        if pcm.stat().st_size != 4608000 * 2:
            raise RuntimeError('Reference PCM sample count differs.')
        audio = root / '01 Reference 1 Audio 1.wav'
        header = struct.pack('<4sI4s4sIHHIIHH4sI', b'RIFF', 36 + pcm.stat().st_size,
            b'WAVE', b'fmt ', 16, 1, 1, 48000, 96000, 2, 16, b'data', pcm.stat().st_size)
        with audio.open('xb') as destination, pcm.open('rb') as source:
            destination.write(header); shutil.copyfileobj(source, destination, length=131072)
        inputs = {p.name: digest(p) for p in (reference, video, pcm, audio)}
        receipt['inputSHA256'] = inputs
        output = root / '01 Reference Gameplay.mp4'
        base_arguments = ['-nostdin', '-hide_banner', '-v', 'error', '-xerror', '-n',
            *SAFE, '-i', str(video), *SAFE, '-i', str(audio), '-map', '0:v:0', '-map', '1:a:0',
            '-c:v', 'copy', '-c:a', 'aac', '-b:a', '192k', '-movflags', '+faststart',
            '-disposition:a:0', 'default', str(output)]
        for coder in ('baseline', 'twoloop', 'fast'):
            row = {'label': coder, 'onlyDifference': [] if coder == 'baseline' else ['-aac_coder:a:0', coder],
                   'validated': False, 'nativeMuxSucceeded': False, 'fullDecodePassed': False}
            receipt['variants'].append(row)
            argv = base_arguments if coder == 'baseline' else base_arguments[:-1] + ['-aac_coder:a:0', coder, base_arguments[-1]]
            try:
                record = command('ffmpeg', argv, 'variant-' + coder + '-mux', 20)
                row['nativeMuxSucceeded'] = True
                row['validation'] = inspect_result(command, root, output, coder)
                row['fullDecodePassed'] = True; row['validated'] = True
            except RuntimeError as error:
                row['failure'] = str(error).replace(str(root), '$FIXTURE')
            row['nativeMuxObservation'] = next(x for x in receipt['commands'] if x['stage'] == 'variant-' + coder + '-mux')
            if any(observation['budgetExceeded'] for observation in receipt['commands']):
                raise RuntimeError('Resource budget exceeded; later variants refused.')
            if not all((root / name).is_file() and digest(root / name) == value for name, value in inputs.items()):
                raise RuntimeError('Shared generated inputs changed; later variants refused.')
            row['sharedInputHashesUnchanged'] = True
            if output.exists():
                if output.is_symlink() or not output.is_file():
                    raise RuntimeError('Unexpected generated output type.')
                preserved = root / (coder + '-result.mp4')
                if preserved.exists() or preserved.is_symlink():
                    raise RuntimeError('Preserved generated result already exists.')
                row['preservedOutput'] = {'name': preserved.name, 'bytes': output.stat().st_size, 'sha256': digest(output)}
                output.rename(preserved)
        receipt['diagnosticCompleted'] = True
        baseline = receipt['variants'][0]['nativeMuxObservation']
        receipt['baselineRunningAtDeadlineReproduced'] = baseline['timedOut'] and baseline['nativeStateBeforeCancellation'] == 'running'
        receipt['validatedExplicitCoderCandidates'] = [r['label'] for r in receipt['variants'][1:] if r['validated']]
        receipt['workaroundProvenOnlyForThisGeneratedFixture'] = (receipt['baselineRunningAtDeadlineReproduced'] and bool(receipt['validatedExplicitCoderCandidates']))
    except BaseException as error:
        receipt['failureType'] = type(error).__name__
        receipt['failure'] = str(error).replace(str(root), '$FIXTURE')
    finally:
        if inputs is not None:
            receipt['inputsUnchanged'] = all((root / name).is_file() and digest(root / name) == value for name, value in inputs.items())
        receipt['selfSHA256'] = digest(Path(__file__).resolve())
        receipt['generatedFiles'] = [{'name': p.name, 'bytes': p.stat().st_size, 'sha256': digest(p)} for p in root.iterdir() if p.is_file()]
        receipt['cleanup'] = {'ownedChildStillRunning': ACTIVE is not None and ACTIVE.poll() is None,
                              'fixturesPreserved': True, 'noOriginalsOrDevicesAccessed': True}
        (root / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
        print(json.dumps({'diagnosticCompleted': receipt['diagnosticCompleted'],
              'baselineRunningAtDeadlineReproduced': receipt.get('baselineRunningAtDeadlineReproduced'),
              'validatedExplicitCoderCandidates': receipt.get('validatedExplicitCoderCandidates', []),
              'workaroundProvenOnlyForThisGeneratedFixture': receipt.get('workaroundProvenOnlyForThisGeneratedFixture', False),
              'versionMismatch': receipt.get('versionMismatch', False)}), flush=True)
    return 0 if (receipt['diagnosticCompleted'] and receipt['inputsUnchanged'] and
                 receipt.get('validatedExplicitCoderCandidates') and not receipt['cleanup']['ownedChildStillRunning']) else 1

if __name__ == '__main__':
    sys.exit(main())
