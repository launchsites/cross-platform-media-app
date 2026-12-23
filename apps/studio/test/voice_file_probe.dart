import 'dart:io';
import 'package:studio_app/voice_engine.dart';

Future<void> main() async {
  await verifyVoiceFiles(Directory.systemTemp);
  stdout.writeln(
    'PASS Windows voice DLL: 2 speakers, late join, gap, tail, mixed WAV',
  );
}

Future<Directory> verifyVoiceFiles(Directory support) async {
  const engine = NativeVoiceEngine();
  void check(bool ok) {
    if (!ok) throw StateError('Voice timing check failed');
  }

  check(engine.supported);

  final dir = await support.createTemp('test-voice-');
  final ok = engine.start({
    'bot': '1',
    'guild': '2',
    'channel': '3',
    'members': ['4', '5'],
    'token': 'synthetic',
    'session': 'synthetic',
    'endpoint': 'fixture.discord.media',
    'folder': dir.path,
    'fixture': true,
    'leadUs': 2000000,
  });
  check(ok && engine.state == 3);

  check(await engine.stop(timelineUs: 13000000) == 1);
  check(engine.state == 0);

  for (final name in ['Speaker-1', 'Speaker-2', 'Voices']) {
    final data = await File('${dir.path}/$name.wav').readAsBytes();
    check(data.length == 1248044);
    check(data.sublist(44, 44 + 192000).every((x) => x == 0));
    check(data.sublist(44 + 864000, 44 + 912000).every((x) => x == 0));
    check(data.sublist(44 + 1200000).every((x) => x == 0));
    check(data.sublist(44 + 576000, 44 + 672000).every((x) => x == 0));
    check(data.sublist(44 + 672000).any((x) => x != 0));
  }
  return dir;
}
