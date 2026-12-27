import 'dart:io';
import 'moment_voice.dart' show validVoiceHeader;

// Both native takes start at game zero, including padding before reconnect.
// Preserve every source mix and stem. Publish only a complete replacement mix.
Future<void> joinVoiceTakes(
  Directory root,
  Directory resumed,
  int leadUs,
) async {
  final mixed = File('${root.path}/Recovered.wav');
  final first = await mixed.exists() ? mixed : File('${root.path}/Voices.wav');
  final second = File('${resumed.path}/Voices.wav');
  Future<int> pcmLength(File file) async {
    final src = await file.open();
    try {
      final header = await src.read(44);
      final size = await src.length();
      if (!validVoiceHeader(header, size)) {
        throw const FormatException('Unexpected voice mix');
      }
      return size;
    } finally {
      await src.close();
    }
  }

  final a = await pcmLength(first);
  final b = await pcmLength(second);
  final boundary = 44 + 2 * (leadUs * 48000 ~/ 1000000);
  if (b <= a || boundary >= b) throw const FormatException('Short voice mix');
  final temp = File('${resumed.path}/combined.tmp');
  final out = await temp.open(mode: FileMode.write);
  try {
    final cut = a < boundary ? a : boundary;
    await for (final block in second.openRead(0, 44)) {
      await out.writeFrom(block);
    }
    await for (final block in first.openRead(44, cut)) {
      await out.writeFrom(block);
    }
    await for (final block in second.openRead(cut)) {
      await out.writeFrom(block);
    }
    await out.flush();
  } finally {
    await out.close();
  }
  if (await pcmLength(temp) != b) {
    throw const FormatException('Incomplete voice mix');
  }
  await temp.rename(mixed.path);
}
