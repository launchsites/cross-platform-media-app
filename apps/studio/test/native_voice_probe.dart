import 'voice_file_probe.dart';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:studio_app/voice_engine.dart';
import 'package:studio_app/application_secrets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final support = await getApplicationSupportDirectory();
  final result = File('${support.path}/native-voice-result');
  final vault = ApplicationSecrets(support);
  const engine = NativeVoiceEngine();
  const key = 'discord.native.qa';
  var stage = 'dynamic symbols';
  void check(bool ok) {
    if (!ok) throw StateError(stage);
  }

  try {
    check(engine.supported);
    stage = 'secure storage';
    await vault.write(key, 'synthetic');
    check(await vault.read(key) == 'synthetic');
    await vault.delete(key);
    stage = 'native decode and alignment';
    final dir = await verifyVoiceFiles(support);
    await result.writeAsString('PASS ${dir.path.split('/').last}', flush: true);
  } catch (e) {
    await result.writeAsString('FAIL $stage ${e.runtimeType}', flush: true);
  }
}
