"""Remux a completed single-program Twitch TS without decoding either track.

Only clear, continuous H.264 (one access unit per PES) and AAC-LC/ADTS.
The caller owns the private directory and publishes only after remux returns.
"""
import os
import re
import stat
import sys
from functools import lru_cache
from array import array
from struct import pack

_CLOCK = 90000
_WRAP = 1 << 33
_MATRIX = pack('>9I', 65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
_START = re.compile(b'\x00\x00\x00?\x01')


def _check(condition):
    if not condition:
        raise ValueError('Unsupported or incomplete transport stream')


def _u32(*values):
    return pack('>' + 'I' * len(values), *values)


def _box(name, *parts):
    return _u32(8 + sum(map(len, parts))) + name + b''.join(parts)


def _table(values):
    if sys.byteorder == 'little':
        values.byteswap()
    return values.tobytes()


def _stamp(data, prefix):
    a, b, c, d, e = data
    _check(a >> 4 == prefix and a & c & e & 1)
    return ((a & 14) << 29) | (b << 22) | ((c >> 1) << 15) | (d << 7) | (e >> 1)


def _pes(data):
    _check(len(data) >= 14 and data[:3] == b'\0\0\1' and data[6] & 240 == 128)
    size = int.from_bytes(data[4:6], 'big')
    _check(not size or size + 6 == len(data))
    flags = data[7] >> 6
    _check(flags in (2, 3) and data[8] >= (10 if flags == 3 else 5))
    pts = _stamp(data[9:14], flags)
    dts = _stamp(data[14:19], 1) if flags == 3 else pts
    return dts, (pts - dts + _WRAP // 2) % _WRAP - _WRAP // 2, data[9 + data[8]:]


@lru_cache(maxsize=8)
def _program(payload, pat):
    # A single, current PAT/PMT section fitting in one transport packet.
    section = payload[1 + payload[0]:]
    _check(len(section) >= 16)
    size = 3 + ((section[1] & 15) << 8) + section[2]
    _check(16 <= size <= len(section) and section[0] == (0 if pat else 2)
           and section[5] & 1 and not any(section[6:8]))
    crc = 0xffffffff
    for byte in section[:size]:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc & 0x80000000 else 0)) & 0xffffffff
    _check(crc == 0)
    if pat:
        _check(size == 16 and any(section[8:10]))
        return ((section[10] & 31) << 8) + section[11]
    pos = 12 + ((section[10] & 15) << 8) + section[11]
    tracks = {}
    while pos < size - 4:
        _check(pos + 5 <= size - 4)
        kind = section[pos]
        if kind in (15, 27):
            _check(kind not in tracks.values())
            tracks[((section[pos + 1] & 31) << 8) + section[pos + 2]] = kind
        pos += 5 + ((section[pos + 3] & 15) << 8) + section[pos + 4]
    _check(pos == size - 4 and len(tracks) == 2)
    return tracks


def _packets(source, size, progress):
    pmt = tracks = None
    pending, counters = {}, {}
    while block := source.read(188 * 4096):
        _check(len(block) % 188 == 0)
        for i in range(0, len(block), 188):
            packet = block[i:i+188]
            _, flags, low, code = packet[:4]
            _check(packet[0] == 71 and not flags & 128 and code & 48)
            pid = ((flags & 31) << 8) | low
            if not code & 16:
                continue
            off = 5 + packet[4] if code & 32 else 4
            _check(off < 188 and not code & 192)
            start = flags & 64
            if 32 <= pid < 8191 and pid != pmt and not tracks:
                raise ValueError('Missing transport program map')
            if pid == 0:
                _check(start)
                value = _program(packet[off:], True)
                _check(pmt is None or pmt == value)
                pmt = value
            elif pid == pmt:
                _check(start)
                value = _program(packet[off:], False)
                _check(tracks is None or tracks == value)
                tracks = value
            elif tracks and pid in tracks:
                if pid in counters:
                    _check((counters[pid] + 1) % 16 == code % 16)
                counters[pid] = code % 16
                if start:
                    if pid in pending:
                        yield tracks[pid], _pes(pending[pid])
                    pending[pid] = bytearray()
                _check(pid in pending and len(pending[pid]) < 8 * 1024 * 1024)
                pending[pid].extend(packet[off:])
        progress(dict(downloaded_bytes=source.tell(), total_bytes=size))
    for pid, data in pending.items():
        yield tracks[pid], _pes(data)


def _dimensions(sps):
    # H.264 4:2:0 progressive, including coded-frame cropping.
    bits = ''.join(f'{b:08b}' for b in sps[1:].replace(b'\0\0\3', b'\0\0'))
    pos = 24

    def read(n=1):
        nonlocal pos
        pos += n
        _check(pos <= len(bits))
        return int(bits[pos-n:pos], 2)

    def ue():
        zeros = 0
        while not read():
            zeros += 1
            _check(zeros < 32)
        return (1 << zeros) - 1 + (read(zeros) if zeros else 0)

    _check(ue() < 32)
    if sps[1] == 100:
        _check(ue() == 1 and ue() == 0 and ue() == 0 and read(2) == 0)
    else:
        _check(sps[1] in (66, 77, 88))
    ue()
    order = ue()
    _check(order in (0, 2))
    if order == 0:
        ue()
    ue()
    read()
    width, height = (ue() + 1) * 16, (ue() + 1) * 16
    _check(read())
    read()
    if read():
        width -= 2 * (ue() + ue())
        height -= 2 * (ue() + ue())
    _check(0 < width <= 8192 and 0 < height <= 8192)
    return width, height


def _run(table, value):
    if table and table[-1] == value:
        table[-2] += 1
    else:
        table.extend((1, value))


class _Track:
    def __init__(self, video):
        self.video = video
        self.sizes, self.offsets = array('I'), array('Q')
        self.times, self.shifts, self.sync = array('I'), array('i'), array('I')
        self.first = self.last = self.duration = 0
        self.scale = _CLOCK
        self.width = self.height = 0
        self.config = {}
        self.descriptions = {}
        self.chunks = array('I')

    def add(self, file, payload):
        _check(payload and len(self.sizes) < 2_000_000)
        self.offsets.append(file.tell())
        self.sizes.append(len(payload))
        file.write(payload)

    def h264(self, file, dts, shift, payload):
        units = _START.split(payload, 1025)
        _check(len(units) <= 1025)
        _check(not any(units[0]) and abs(shift) <= _CLOCK)
        frame = bytearray()
        key = picture = False
        for unit in units[1:]:
            _check(unit and not unit[0] & 128)
            kind = unit[0] & 31
            if kind in (7, 8):
                _check(len(unit) <= 4096 and not picture)
                self.config[kind] = bytes(unit)
                continue
            if kind in (1, 5):
                _check(len(unit) > 1)
                if unit[1] & 128:  # first_mb_in_slice == 0
                    _check(not picture)
                    picture = True
                key |= kind == 5
            _check(kind != 9 or not picture)
            frame.extend(_u32(len(unit)))
            frame.extend(unit)
        _check(picture and len(self.config) == 2)
        # VODs can switch encoder profile at keyframes. Point each run
        # of samples at its own decoder configuration (stsc -> stsd).
        pair = self.config[7], self.config[8]
        entry = self.descriptions.setdefault(pair, len(self.descriptions) + 1)
        if not self.chunks or self.chunks[-1] != entry:
            _check(key and entry <= 64)
            self.chunks.extend((len(self.sizes) + 1, 1, entry))
        if key:
            self.sync.append(len(self.sizes) + 1)
        if self.sizes:
            delta = (dts - self.last) % _WRAP
            _check(0 < delta <= 10 * _CLOCK)
            _run(self.times, delta)
            self.duration += delta
        else:
            _check(key)
            self.first = dts
        self.last = dts
        _run(self.shifts, shift)
        self.add(file, frame)

    def aac(self, file, dts, shift, payload):
        _check(not shift and payload)
        if not self.sizes:
            self.first = dts
        else:
            expected = round(self.duration * _CLOCK / self.scale)
            _check(abs((dts - self.first) % _WRAP - expected) < 4500)
        pos = 0
        while pos < len(payload):
            a, b, c, d, e, f, g = payload[pos:pos+7]
            _check(a == 255 and b & 247 == 241 and c >> 6 == 1 and not g & 3)
            idx, channels = c >> 2 & 15, ((c & 1) << 2) | (d >> 6)
            _check(idx in (3, 4, 5) and channels in (1, 2))
            config = (idx, channels)
            _check(self.config.setdefault(0, config) == config)
            self.scale = (48000, 44100, 32000)[idx-3]
            size = ((d & 3) << 11) | (e << 3) | (f >> 5)
            _check(7 < size <= len(payload) - pos)
            self.add(file, payload[pos+7:pos+size])
            pos += size
            self.duration += 1024
            _run(self.times, 1024)

    def description(self, pair=None):
        base = bytes(6) + b'\0\1'
        if self.video:
            sps, pps = pair
            dimensions = _dimensions(sps)
            _check(not self.width or dimensions == (self.width, self.height))
            self.width, self.height = dimensions
            avcc = _box(b'avcC', b'\1', sps[1:4], b'\xff\xe1', pack('>H', len(sps)),
                        sps, b'\1', pack('>H', len(pps)), pps)
            return _box(b'avc1', base, bytes(16), pack('>HH', self.width, self.height),
                        _u32(72 << 16, 72 << 16, 0), b'\0\1', bytes(32), b'\0\x18\xff\xff', avcc,
                        _box(b'pasp', _u32(1, 1)))
        idx, channels = self.config[0]
        asc = pack('>H', (2 << 11) | (idx << 7) | (channels << 3))
        esds = _box(b'esds', _u32(0), b'\x03\x19\0\2\0\x04\x11\x40\x15',
                    bytes(11), b'\x05\x02', asc, b'\x06\x01\x02')
        return _box(b'mp4a', base, bytes(8), pack('>HHII', channels, 16, 0, self.scale << 16), esds)

    def track(self, delay):
        # Movie clock 90 kHz. Delay in that clock. Each sample is one chunk.
        if self.video:
            entries = [self.description(pair) for pair in self.descriptions]
        else:
            entries = [self.description()]
            self.chunks.extend((1, 1, 1))
        index = 1 if self.video else 2
        length = round(self.duration * _CLOCK / self.scale)
        skip = self.shifts[1] if self.video else 0
        lead = _u32(delay, 0xffffffff, 65536) if delay > 0 else b''
        edits = _box(b'edts', _box(b'elst', _u32(0, 2 if lead else 1), lead, _u32(length, skip, 65536)))
        tkhd = _box(b'tkhd', _u32(7, 0, 0, index, 0, length + delay, 0, 0, 0,
                                  0 if self.video else 1 << 24), _MATRIX,
                    _u32(self.width << 16, self.height << 16))
        mdhd = _box(b'mdhd', _u32(0, 0, 0, self.scale, self.duration, 0x55c40000))
        hdlr = _box(b'hdlr', bytes(8), b'vide' if self.video else b'soun', bytes(13))
        head = _box(b'vmhd', _u32(1, 0, 0)) if self.video else _box(b'smhd', bytes(8))
        dinf = _box(b'dinf', _box(b'dref', _u32(0, 1), _box(b'url ', _u32(1))))
        extra = b''
        if self.video:
            extra = _box(b'stss', _u32(0, len(self.sync)), _table(self.sync))
            if len(self.shifts) > 2 or self.shifts[1]:
                extra += _box(b'ctts', _u32(0, len(self.shifts)//2), _table(self.shifts))
        count = len(self.sizes)
        stbl = _box(b'stbl', _box(b'stsd', _u32(0, len(entries)), *entries),
                    _box(b'stts', _u32(0, len(self.times)//2), _table(self.times)),
                    extra, _box(b'stsc', _u32(0, len(self.chunks)//3), _table(self.chunks)),
                    _box(b'stsz', _u32(0, 0, count), _table(self.sizes)),
                    _box(b'co64', _u32(0, count), _table(self.offsets)))
        return _box(b'trak', tkhd, edits, _box(b'mdia', mdhd, hdlr, _box(b'minf', head, dinf, stbl)))


def _write(source, file, size, progress):
    file.write(_box(b'ftyp', b'isom', _u32(512), b'isomiso2avc1mp41'))
    start = file.tell()
    # Leave room for front-loaded metadata. A very low bitrate source may
    # need more space, in which case append moov without rewriting the payload.
    reserve = min(64 << 20, max(64 << 10, size // 200))
    file.seek(start + reserve + 16)
    video, audio = _Track(True), _Track(False)
    for kind, pes in _packets(source, size, progress):
        if kind == 27:
            video.h264(file, *pes)
        else:
            audio.aac(file, *pes)
    _check(video.times and audio.sizes)
    last = round(video.duration / (len(video.sizes) - 1))
    video.duration += last
    _run(video.times, last)
    # Make composition offsets unsigned for older players and align the
    # first presentation timestamp (not the earlier decoding timestamp).
    first_shift = video.shifts[1]
    minimum = min(video.shifts[1::2])
    if minimum < 0:
        for index in range(1, len(video.shifts), 2):
            video.shifts[index] -= minimum
    delay = (audio.first - video.first - first_shift + _WRAP // 2) % _WRAP - _WRAP // 2
    _check(abs(delay) < _CLOCK)
    audio_duration = round(audio.duration * _CLOCK / audio.scale)
    _check(abs(audio_duration + delay - video.duration) < _CLOCK)
    length = max(video.duration, audio_duration + delay) + max(0, -delay)
    mvhd = _box(b'mvhd', _u32(0, 0, 0, _CLOCK, length, 65536, 1 << 24),
                bytes(8), _MATRIX, bytes(24), _u32(3))
    movie = _box(b'moov', mvhd, video.track(max(0, -delay)), audio.track(max(0, delay)))
    end = file.tell()
    file.seek(start)
    if len(movie) + 8 <= reserve:
        file.write(movie)
    file.write(_u32(start + reserve - file.tell()) + b'free')
    file.seek(start + reserve)
    file.write(pack('>I4sQ', 1, b'mdat', end - start - reserve))
    if len(movie) + 8 > reserve:
        file.seek(end)
        file.write(movie)


def remux(source_path, output_path, progress):
    """Create a new MP4 beside a private download. Never overwrite either path."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(source_path, flags), 'rb') as source:
        before = os.fstat(source.fileno())
        _check(stat.S_ISREG(before.st_mode) and before.st_size > 0)
        output = open(output_path, 'xb')
        try:
            with output:
                _write(source, output, before.st_size, progress)
                after = os.fstat(source.fileno())
                _check(before.st_size == after.st_size and before.st_mtime_ns == after.st_mtime_ns)
                output.flush()
                os.fsync(output.fileno())
        except BaseException:
            os.unlink(output_path)
            raise
