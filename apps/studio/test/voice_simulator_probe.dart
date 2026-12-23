import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:studio_app/application_secrets.dart';
import 'dart:convert';
import 'package:uuid/uuid.dart';

// Run only with the isolated synthetic helper in tools/discord-voice/test-support.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final root = await getApplicationSupportDirectory();
  final vault = ApplicationSecrets(root);
  final result = File('${root.path}/voice-probe-result');
  const fixture = 'studio.voice.simulator.fixture';
  var stage = 'read test input';
  void check(bool ok) {
    if (!ok) throw StateError(stage);
  }

  try {
    final input = File('${root.path}/voice-probe-input');
    final lines = await input.readAsLines();
    final port = int.parse(lines.first);
    check(port > 49000 && port < 65536);
    if (lines.length == 2) {
      stage = 'pair';
      final paired = await VoiceBridge(lines.last, port: port).request('pair');
      final key = paired['device'] as String;
      stage = 'keychain';
      await vault.write(fixture, key);
      check(await vault.read(fixture) == key);
      await result.writeAsString('PAIRED', flush: true);
      return;
    }
    stage = 'restore';
    final key = await vault.read(fixture);
    check(key != null);
    final client = VoiceBridge(key!, port: port);
    stage = 'discover';
    final channels = (await client.request('channels'))['channels'] as List;
    check(channels.single['name'] == 'Synthetic test');
    stage = 'start';
    final id = const Uuid().v4();
    final data = await client.request(
      'start',
      channel: channels.single['id'] as String,
      id: id,
    );
    check(data['done'] == false);
    stage = 'receive';
    for (var i = 0; i < 25; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final status = await client.request('status', id: id);
      if (status['state'] == 'Recording voices') break;
      check(i < 24);
    }
    stage = 'stop';
    final done = await client.request('stop', id: id);
    check(done['done'] == true && done['state'] == 'Voices saved on the Mac');
    stage = 'unpair';
    await client.request('forget');
    check((await client.request('channels'))['unpaired'] == true);
    await vault.delete(fixture);
    check(await vault.read(fixture) == null);
    await result.writeAsString('PASSED', flush: true);
  } catch (e) {
    await result.writeAsString('FAILED $stage ${e.runtimeType}', flush: true);
  }
}

class VoiceBridge {
  VoiceBridge(this.code, {this.port = 42761});
  final int port;
  final String code;

  Future<Map<String, dynamic>> request(
    String action, {
    String? id,
    String? channel,
  }) async {
    final http = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final request = await http.postUrl(Uri.parse('http://127.0.0.1:$port/'));
      request.followRedirects = false;
      request.headers.set('Authorization', 'Bearer $code');
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({'action': action, 'id': id, 'channel': channel}),
      );
      final response = await request.close();
      if (response.statusCode != 200) {
        throw const HttpException('Pairing failed');
      }
      return jsonDecode(await response.transform(utf8.decoder).join())
          as Map<String, dynamic>;
    } finally {
      http.close(force: true);
    }
  }
}
