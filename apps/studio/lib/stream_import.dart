import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart' show MediaToolchain;
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'stream_import_direct.dart';
import 'storage_policy.dart';
import 'stream_import_embedded.dart';
import 'stream_import_service.dart';
export 'stream_import_service.dart' show StreamImport;

Future<void> importStream(
  BuildContext context, {
  required Directory support,
  required String workspaceId,
  ReplayRoom? makeRoom,
  required String? ffmpegPath,
  required Future<void> Function(StreamImport item) publish,
}) async {
  final sent = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _ImportDialog(support, workspaceId, ffmpegPath, publish, makeRoom),
  );
  if (sent == true && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Video queued. Follow it in Transfers.')),
    );
  }
}

class _ImportDialog extends StatefulWidget {
  const _ImportDialog(
    this.support,
    this.workspace,
    this.ffmpeg,
    this.publish,
    this.makeRoom,
  );
  final ReplayRoom? makeRoom;
  final Directory support;
  final String workspace;
  final String? ffmpeg;
  final Future<void> Function(StreamImport) publish;
  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final _name = TextEditingController();
  final _link = TextEditingController();
  late final _service = StreamImportService(widget.support, widget.workspace);
  late final _direct = DirectReplay(widget.support, widget.workspace);
  final _embedded = EmbeddedReplay();
  bool _paused = false;
  Future<void> _reserve(int bytes, [void Function()? pauseForSpace]) async {
    final callback = widget.makeRoom;
    if (callback == null) return;
    bool active() => mounted && !_paused;
    await callback(bytes, (message) {
      pauseForSpace?.call();
      if (active()) setState(() => _progress = ImportProgress(message));
    }, active);
    if (!active()) {
      throw const ImportFailure(
        'Download paused. Use the same link to continue.',
      );
    }
  }

  void _pause() {
    _paused = true;
    _embedded.pause();
    _service.pause();
    _direct.pause();
  }

  DateTime? _recorded;
  File? _video;
  String _source = 'File';
  String? _error;
  ImportProgress? _progress;
  bool _downloading = false;
  bool get _busy => _progress != null;
  @override
  void dispose() {
    _pause();
    _name.dispose();
    _link.dispose();
    super.dispose();
  }

  Future<void> _chooseDate() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: _recorded ?? now,
      firstDate: DateTime(2000),
      lastDate: now,
      helpText: 'When did you play?',
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_recorded ?? now),
      helpText: 'What time did the recording start?',
    );
    if (time != null && mounted) {
      setState(
        () => _recorded = DateTime(
          date.year,
          date.month,
          date.day,
          time.hour,
          time.minute,
        ),
      );
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _paused = false;
      _error = null;
      _progress = const ImportProgress('Checking video…');
    });
    try {
      await action();
    } on ImportFailure catch (e) {
      _error = e.message;
    } on StateError catch (e) {
      _error = e.message;
    } catch (_) {
      _error =
          'Couldn’t import this video. Check your connection and available storage, then try again.';
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _fetch() async {
    if ((Platform.isIOS && !EmbeddedReplay.available) ||
        Uri.tryParse(_link.text.trim())?.path.toLowerCase().endsWith('.mp4') ==
            true) {
      setState(() {
        _downloading = true;
        _progress = const ImportProgress('Opening replay…');
      });
      _video = await _direct.download(_link.text, (progress) {
        if (mounted) setState(() => _progress = progress);
      }, reserveBytes: widget.makeRoom == null ? null : _reserve);
      _source = 'File';
      _recorded = null;
      return;
    }
    final link = ReplayLink.parse(_link.text);
    if (EmbeddedReplay.available) {
      setState(() {
        _downloading = true;
        _progress = const ImportProgress('Finding replay…');
      });
      final file = _service.replay(link);
      DateTime? date;
      for (var retry = 0; ; retry++) {
        try {
          date = await _embedded.download(link, file, (progress) {
            if (mounted) setState(() => _progress = progress);
          }, reserveBytes: widget.makeRoom == null ? null : _reserve);
          break;
        } on ReplaySpacePause {
          if (_paused || !mounted || retry >= 3) {
            throw const ImportFailure(
              'Download paused. Use the same link to continue.',
            );
          }
          setState(
            () => _progress = const ImportProgress('Resuming download…'),
          );
        }
      }
      _video = file;
      _source = link.platform;
      _recorded = date?.toLocal();
      return;
    }
    final tool = _service.downloader;
    if (!await tool.verified()) {
      if (!mounted) return;
      final approved = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Install the replay downloader?'),
          content: const Text(
            'Studio uses yt-dlp for your own replays. Download the Windows tool from its official GitHub release (about 24 MB) and verify it on this PC?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Install and continue'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted) return;
      try {
        await tool.install((value) {
          if (mounted) {
            setState(
              () => _progress = ImportProgress(
                'Installing replay downloader…',
                value,
              ),
            );
          }
        });
      } catch (_) {
        throw const ImportFailure(
          'The downloader couldn’t be installed or verified. Try again or choose a saved MP4.',
        );
      }
    }
    if (!mounted) return;
    setState(() {
      _downloading = true;
      _progress = const ImportProgress('Finding replay…');
    });
    final date = await _service.download(link, widget.ffmpeg!, (value) {
      if (mounted) setState(() => _progress = value);
    }, reserveBytes: widget.makeRoom == null ? null : _reserve);
    _video = _service.replay(link);
    _source = link.platform;
    _recorded = date?.toLocal();
  }

  Future<void> _chooseFile() async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: 'MP4 video',
          extensions: ['mp4'],
          uniformTypeIdentifiers: ['public.mpeg-4'],
        ),
      ],
    );
    if (file == null) return;
    _video = File(file.path);
    _source = 'File';
    _recorded = null;
  }

  Future<void> _share() async {
    await _service.submit(
      video: _video!,
      tools: widget.ffmpeg == null
          ? const MediaToolchain()
          : MediaToolchain(
              ffmpegPath: widget.ffmpeg!,
              ffprobePath: p.join(p.dirname(widget.ffmpeg!), 'ffprobe.exe'),
            ),
      source: _source,
      name: _name.text,
      recorded: _recorded!,
      publish: widget.publish,
    );
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final strings = MaterialLocalizations.of(context);
    final date = _recorded;
    final canDownload =
        Platform.isIOS || (Platform.isWindows && widget.ffmpeg != null);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('Import stream'),
        scrollable: true,
        content: SizedBox(
          width: 410,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_video == null) ...[
                if (canDownload) ...[
                  Text(
                    Platform.isIOS && !EmbeddedReplay.available
                        ? 'Choose an MP4 from Files or paste a direct MP4 link from Google Cloud Storage, Amazon S3 or Azure. For Twitch, YouTube and Kick links use Studio on Windows.'
                        : 'Paste your finished Twitch, YouTube or Kick replay. Use the same link again to resume a download.',
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _link,
                    enabled: !_busy,
                    autocorrect: false,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(labelText: 'Replay link'),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: _busy ? null : () => _run(_fetch),
                    child: const Text('Download replay'),
                  ),
                ] else
                  const Text(
                    'Choose your saved replay from Files. You can also import a link in Studio on Windows.',
                  ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _run(_chooseFile),
                  child: const Text('Choose MP4'),
                ),
              ] else ...[
                Text(
                  _source == 'Twitch' && date != null
                      ? 'Twitch may give the time this replay was posted. Check the start time in your local time.'
                      : 'Check when the recording started in your local time.',
                ),
                TextField(
                  controller: _name,
                  enabled: !_busy,
                  onChanged: (_) => setState(() {}),
                  maxLength: 64,
                  decoration: const InputDecoration(
                    labelText: 'Who’s playing?',
                  ),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : _chooseDate,
                  child: Text(
                    date == null
                        ? 'Choose date and time'
                        : '${strings.formatMediumDate(date)} · ${strings.formatTimeOfDay(TimeOfDay.fromDateTime(date))}',
                  ),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _video = null;
                          _paused = false;
                          _error = null;
                        }),
                  child: const Text('Choose another video'),
                ),
                const Text(
                  'Everyone in the current workspace will be able to watch this video.',
                ),
              ],
              if (_progress case final progress?) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(value: progress.fraction),
                const SizedBox(height: 10),
                Text(progress.message),
              ],
              if (_error != null)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          if (_downloading)
            TextButton(onPressed: _pause, child: const Text('Pause'))
          else
            TextButton(
              onPressed: _busy ? null : () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          if (_video != null)
            FilledButton(
              onPressed: _busy || date == null || _name.text.trim().isEmpty
                  ? null
                  : () => _run(_share),
              child: const Text('Share video'),
            ),
        ],
      ),
    );
  }
}
