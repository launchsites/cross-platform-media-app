import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:studio_app/discord_call.dart';
import 'package:studio_app/discord_voice.dart';
import 'package:path_provider/path_provider.dart';

bool requested = false;

class SoloCheck extends DiscordCall {
  SoloCheck(super.api, super.onLost);
  @override
  void checkRoom(VoiceRoom selected) {
    if (selected.members.length != 1) {
      throw const VoiceFailure('Solo test requires one person.');
    }
    if (!requested) {
      throw const VoiceFailure('Solo channel found. No recording requested.');
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dir = await getApplicationSupportDirectory();
  final once = File('${dir.path}/solo-once');
  if (await once.exists()) {
    requested =
        DateTime.now().difference(await once.lastModified()).inSeconds < 15;
    await once.delete();
  }
  final log = File('${dir.path}/solo-status');
  await log.writeAsString('Starting\n');
  final voice = VoiceController(makeCall: SoloCheck.new);
  String last = '';
  void report() {
    final status = voice.status.startsWith('Recording voices')
        ? 'Receiving audio'
        : voice.status.split('Saved in Files').first;
    if (last != status) {
      log.writeAsStringSync('$status\n', mode: FileMode.append);
      last = status;
    }
  }

  await voice.load();
  if (!voice.connected) {
    await log.writeAsString('Bot unavailable\n', mode: FileMode.append);
    return;
  }
  voice.addListener(report);
  await voice.begin();
  final time = Stopwatch()..start();
  while (voice.active && time.elapsed.inSeconds < 25) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  await voice.end();
  while (voice.saving) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  await log.writeAsString('Finished\n', mode: FileMode.append);
}
