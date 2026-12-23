"""Bundled private iOS replay importer. No cookies, prompts, plugins or subprocesses."""
import os
import re
import yt_dlp
import time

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
    progress({})
    return (recording_time(info, int(time.time())), files[0][0], files[1][0])


def download(url, dest, report):
    if not re.fullmatch(
        r'https://(?:www\.twitch\.tv/videos/[0-9]{1,20}|www\.youtube\.com/watch\?v=[\w-]{11}|kick\.com/[\w-]{1,50}/videos/[\da-fA-F-]{36})',
        url, re.ASCII):
        return -3

    class Pause(BaseException):
        pass

    def progress(event):
        if report(int(event.get('downloaded_bytes') or 0),
                  int(event.get('total_bytes') or event.get('total_bytes_estimate') or 0),
                  int(event.get('eta') or -1)):
            raise Pause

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
        return recording_time(info, int(time.time()))
    except Pause:
        return -1
    except Exception:
        return -3
