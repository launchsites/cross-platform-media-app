"""Bundled private iOS replay importer. No cookies, prompts, plugins or subprocesses."""
import os
import re
import yt_dlp
import time
import stat

def recording_time(info, now):
    for key in ("release_timestamp", "timestamp"):
        try:
            seconds = int(float(info.get(key)))
        except (TypeError, ValueError, OverflowError):
            continue
        if 946684800 <= seconds <= now:
            return seconds
    return 0

class Quiet:
    def debug(self, *_args, **_kwargs): pass
    info = warning = error = debug

def fragment_duration_offset(header, length):
    """Recognize a complete single-track, indexed YouTube DASH download."""
    def integer(i):
        return int.from_bytes(header[i:i+4], 'big')

    def box(start, end, name, minimum=8):
        found = None
        while start + 8 <= end:
            size = integer(start)
            if size < 8 or start + size > end:
                return None
            if header[start+4:start+8] == name:
                if found is not None or size < minimum:
                    return None
                found = start
            start += size
        return found if start == end else None

    def child(parent, name, minimum=8):
        if parent is None:
            return None
        return box(parent + 8, parent + integer(parent), name, minimum)

    # Only touch the specific layout whose empty initial sample table is
    # counted as a whole movie by AVFoundation before it reads the fragments.
    if len(header) < 32 or header[4:8] != b'ftyp':
        return None
    movie = integer(0)
    index = movie + integer(movie)
    if (movie < 8 or index + 32 > len(header) or
            header[movie+4:movie+8] != b'moov' or header[index+4:index+8] != b'sidx' or
            integer(index+8) or integer(index+20) or integer(index+24)):
        return None
    media = child(child(movie, b'trak'), b'mdia')
    table = child(child(media, b'minf'), b'stbl')
    sizes = child(table, b'stsz', 20)
    times = child(table, b'stts', 16)
    mdhd = child(media, b'mdhd', 32)
    if (child(child(movie, b'mvex'), b'trex', 32) is None or
            sizes is None or times is None or mdhd is None or
            integer(sizes+16) or integer(times+12) or integer(mdhd+8) or
            integer(mdhd+20) != integer(index+16) or not integer(mdhd+20)):
        return None
    count = int.from_bytes(header[index+30:index+32], 'big')
    first = index + 32 + count * 12
    if (not count or first != index + integer(index) or
            header[first+4:first+8] != b'moof'):
        return None
    total = 0
    offset = first
    for i in range(index + 32, first, 12):
        size = integer(i)
        if not 8 <= size < 2**31 or not integer(i+4):
            return None
        total += integer(i+4)
        offset += size
    if offset == length and total == integer(mdhd+24):
        return mdhd + 24
    return None


def prepare_fragmented_track(path):
    # Only our complete, private, re-downloadable yt-dlp track is eligible.
    # Set the empty sample table's duration to zero. Leave encoded samples,
    # edit lists, movie duration and all fragment timestamps untouched.
    with os.fdopen(os.open(path, os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK), 'r+b') as track:
        info = os.fstat(track.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError('Invalid replay track')
        offset = fragment_duration_offset(track.read(1024 * 1024), info.st_size)
        if offset is not None:
            track.seek(offset)
            track.write(bytes(4))
            track.flush()
            os.fsync(track.fileno())


def youtube_tracks(url, dest, options, progress):
    """Download two exactly identified, independently resumable tracks if needed."""
    selector = ("b[ext=mp4][vcodec^=avc][acodec^=mp4a]/"
                "bv[ext=mp4][vcodec^=avc][protocol=https]+"
                "ba[ext=m4a][acodec^=mp4a][protocol=https]/b[ext=mp4]")
    with yt_dlp.YoutubeDL(dict(options, format=selector)) as client:
        info = client.extract_info(url, download=False)
    if not info or info.get('is_live') or info.get('live_status') == 'is_upcoming':
        return -3
    selected = info.get('requested_formats')
    if not selected:
        return None
    if len(selected) != 2:
        return -3
    files = []
    for track, extension, codec, prefix in (
        (selected[0], 'mp4', 'vcodec', 'avc'),
        (selected[1], 'm4a', 'acodec', 'mp4a'),
    ):
        identifier = str(track.get('format_id', ''))
        if (not re.fullmatch(r'[0-9]{1,8}', identifier) or
                not track.get(codec, '').startswith(prefix) or
                track.get('ext') != extension or track.get('protocol') != 'https'):
            return -3
        path = dest + '.' + identifier + '.' + extension
        files.append((path, identifier))
    for path, identifier in files:
        progress({})
        with yt_dlp.YoutubeDL(dict(options, format=identifier, outtmpl=path)) as client:
            saved = client.extract_info(url, download=True)
        if (not saved or saved.get('id') != info.get('id') or
                not os.path.isfile(path) or os.path.islink(path)):
            return -3
    for path, _ in files:
        prepare_fragmented_track(path)
    progress({})
    return (recording_time(info, int(time.time())), files[0][0], files[1][0])


def finish_twitch(dest, report):
    """A completed native HLS download can still be TS despite its MP4 name."""
    before = os.lstat(dest)
    if not stat.S_ISREG(before.st_mode):
        raise ValueError('Invalid replay')
    with open(dest, 'rb') as stream:
        header = stream.read(377)
    if header[4:8] == b'ftyp':
        return
    if header[::188] != b'GGG':
        raise ValueError('Unsupported replay')
    from studio_ts import remux

    def joining(event):
        size = max(1, event.get('total_bytes', 0))
        # Use the existing native join indicator, including cancellation.
        report(min(999, event.get('downloaded_bytes', 0) * 1000 // size), -2, -1)

    temporary = dest + '.joining-twitch.mp4'
    # The bridge serialises runs. A force quit may leave a partial join here.
    if os.path.lexists(temporary):
        if not stat.S_ISREG(os.lstat(temporary).st_mode):
            raise ValueError('Invalid join path')
        os.unlink(temporary)
    joining({})
    remux(dest, temporary, joining)
    try:
        report(1000, -2, -1)
        after = os.lstat(dest)
        if not os.path.samestat(before, after) or before.st_mtime_ns != after.st_mtime_ns:
            raise ValueError('Replay changed during join')
        os.replace(temporary, dest)
    finally:
        if os.path.isfile(temporary):
            os.unlink(temporary)


def download(url, dest, report):
    if not re.fullmatch(
        r'https://(?:www\.twitch\.tv/videos/[0-9]{1,20}|www\.youtube\.com/watch\?v=[\w-]{11}|kick\.com/[\w-]{1,50}/videos/[\da-fA-F-]{36})',
        url, re.ASCII):
        return -3

    class Pause(BaseException):
        pass

    def notify(count, total, eta):
        if report(count, total, eta):
            raise Pause

    def progress(event):
        notify(int(event.get('downloaded_bytes') or 0),
                  int(event.get('total_bytes') or event.get('total_bytes_estimate') or 0),
                  int(event.get('eta') or -1))

    def completed(info, *, incomplete):
        if info.get("is_live") or info.get("live_status") in ("is_live", "is_upcoming"):
            return "Wait for the replay"
        return None

    options = dict(
        logger=Quiet(), quiet=True, noprogress=True, noplaylist=True,
        cachedir=False, js_runtimes={}, remote_components=[],
        continuedl=True, skip_unavailable_fragments=False, socket_timeout=25,
        retries=5, fragment_retries=5, match_filter=completed,
        progress_hooks=[progress], outtmpl=dest, fixup="never",
        ffmpeg_location=os.path.join(os.path.dirname(__file__), "unsupported"),
        hls_prefer_native=True, format="b[ext=mp4][vcodec^=?avc]/b[ext=mp4]",
    )
    try:
        progress({})
        if url.startswith('https://www.youtube.com/') and not os.path.isfile(dest):
            pair = youtube_tracks(url, dest, options, progress)
            if pair is not None:
                return pair
        with yt_dlp.YoutubeDL(options) as ydl:
            info=ydl.extract_info(url,download=True)
        if not info or not os.path.isfile(dest):
            return -3
        if url.startswith('https://www.twitch.tv/'):
            try:
                finish_twitch(dest, notify)
            except (ValueError, OSError):
                return -4
        return recording_time(info, int(time.time()))
    except Pause:
        return -1
    except Exception:
        return -3
