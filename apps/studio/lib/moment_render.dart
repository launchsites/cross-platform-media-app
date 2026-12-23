import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';

/// Each slice becomes a closed, checked file before joining. Generated local
/// names keep user-supplied text out of the concat list and command syntax.
Future<String> renderDesktopMoments(
  Directory parent,
  List<Map<String, Object>> lanes,
  MediaToolchain tools, {
  List<Map<String, Object?>> voices = const [],
}) async {
  final temp = await parent.createTemp('.studio-clips-');
  final stage = await temp.createTemp('parts-');
  try {
    var number = 0;
    for (final lane in lanes) {
      final rows = lane['slices'] as List;
      final list = <String>[];
      var length = 0;
      for (final slice in rows) {
        final file = slice['path'] as String?;
        final time = ((slice['durationUs'] as int) / 1e6).toStringAsFixed(6);
        length += slice['durationUs'] as int;
        final name = 'part-${list.length}.mp4';
        final out = p.join(stage.path, name);
        bool audio = false;
        if (file != null) {
          final streams = await tools.run(tools.ffprobePath, [
            '-v',
            'error',
            '-select_streams',
            'a:0',
            '-show_entries',
            'stream=index',
            '-of',
            'csv=p=0',
            file,
          ]);
          audio = streams.trim().isNotEmpty;
        }
        await tools.run(tools.ffmpegPath, [
          '-nostdin',
          '-loglevel',
          'error',
          '-n',
          if (file == null) ...[
            '-f',
            'lavfi',
            '-i',
            'color=black:s=1920x1080:r=30',
          ] else ...[
            '-ss',
            ((slice['offsetUs'] as int) / 1e6).toStringAsFixed(6),
            '-i',
            file,
          ],
          if (!audio) ...['-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo'],
          '-map',
          '0:v:0',
          '-map',
          audio ? '0:a:0' : '1:a:0',
          '-t',
          time,
          '-vf',
          'scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,tpad=stop_mode=clone:stop_duration=1',
          '-af',
          'aresample=48000,apad',
          '-ac',
          '2',
          '-c:a',
          'aac',
          '-b:a',
          '192k',
          '-c:v',
          'libx264',
          '-threads',
          '3',
          '-preset',
          'veryfast',
          '-crf',
          '17',
          '-pix_fmt',
          'yuv420p',
          out,
        ]);
        list.add("file '$name'\nduration $time");
      }
      final manifest = File(p.join(stage.path, 'list.txt'));
      await manifest.writeAsString('${list.join('\n')}\n', flush: true);
      final label = (lane['name'] as String)
          .replaceAll(RegExp(r'[^a-zA-Z0-9 _-]'), '')
          .trim();
      final output = p.join(
        temp.path,
        '${++number} - ${label.isEmpty ? 'Player' : label.substring(0, label.length.clamp(0, 42))}.mp4',
      );
      await tools.run(tools.ffmpegPath, [
        '-nostdin',
        '-loglevel',
        'error',
        '-n',
        '-f',
        'concat',
        '-safe',
        '1',
        '-i',
        manifest.path,
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        output,
      ]);
      final probe = jsonDecode(
        await tools.run(tools.ffprobePath, [
          '-v',
          'error',
          '-show_entries',
          'format=duration:stream=codec_type',
          '-of',
          'json',
          output,
        ]),
      );
      final types = (probe['streams'] as List)
          .map((e) => e['codec_type'])
          .toSet();
      if (!types.containsAll(['video', 'audio']) ||
          (double.parse(probe['format']['duration']) - length / 1e6).abs() >
              .2) {
        throw StateError(
          'Clip timing could not be confirmed. The original files are safe.',
        );
      }
      await for (final f in stage.list(followLinks: false)) {
        await f.delete();
      }
    }
    if (voices.isNotEmpty) await _renderDialogue(voices, temp, stage, tools);
    await stage.delete();
    final destination = p.join(
      parent.path,
      'Highlights ${p.basename(temp.path).split('-').last}',
    );
    return (await temp.rename(destination)).path;
  } catch (_) {
    if (await temp.exists()) await temp.delete(recursive: true);
    rethrow;
  }
}

Future<void> _renderDialogue(
  List<Map<String, Object?>> voices,
  Directory temp,
  Directory stage,
  MediaToolchain tools,
) async {
  final raw = File(p.join(stage.path, 'speech.pcm'));
  final out = await raw.open(mode: FileMode.writeOnly);
  final zeros = Uint8List(96000);
  var totalUs = 0, frames = 0;
  try {
    for (final slice in voices) {
      totalUs += slice['durationUs'] as int;
      final until = (totalUs * 48 + 500) ~/ 1000;
      var remaining = (until - frames) * 2;
      frames = until;
      final path = slice['path'] as String?;
      if (path != null) {
        final file = File(path);
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw StateError('Voice file changed during export.');
        }
        final first = 44 + ((slice['offsetUs'] as int) * 48 ~/ 1000) * 2;
        await for (final block in file.openRead(first, first + remaining)) {
          await out.writeFrom(block);
          remaining -= block.length;
        }
        if (remaining > 4) {
          throw StateError('The saved voice recording is incomplete.');
        }
      }
      while (remaining > 0) {
        final count = remaining.clamp(0, zeros.length);
        await out.writeFrom(zeros, 0, count);
        remaining -= count;
      }
    }
  } finally {
    await out.close();
  }
  await tools.run(tools.ffmpegPath, [
    '-nostdin',
    '-loglevel',
    'error',
    '-n',
    '-f',
    's16le',
    '-ar',
    '48000',
    '-ac',
    '1',
    '-i',
    raw.path,
    '-c:a',
    'aac',
    '-b:a',
    '160k',
    p.join(temp.path, 'Voices.m4a'),
  ]);
  await raw.delete();
}
