import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/application_secrets.dart';
import 'package:studio_app/discord_call.dart';
import 'package:studio_app/discord_voice.dart';
import 'package:studio_app/voice_engine.dart';

Json guild() => {
  'id': '100',
  'owner_id': '8',
  'roles': [
    {'id': '100', 'permissions': '1049600'},
  ],
  'channels': [
    {'id': '7', 'type': 2, 'name': 'QA', 'permission_overwrites': <Json>[]},
  ],
  'voice_states': [
    for (final id in ['10', '20'])
      <String, dynamic>{
        'user_id': id,
        'channel_id': '7',
        'member': {
          'user': <String, dynamic>{'id': id},
          'roles': [],
        },
      },
  ],
};

class MemorySecrets implements ApplicationSecrets {
  String? value;
  @override
  Future<String?> read(String key) async => value;
  @override
  Future<void> write(String key, String value) async {
    this.value = value;
  }

  @override
  Future<void> delete(String key) async {
    value = null;
  }
}

class Engine implements VoiceEngine {
  int? lead, stopAt;
  int starts = 0, stops = 0;
  @override
  bool supported = true;
  @override
  int state = 3;
  @override
  bool start(Json config) {
    lead = config['leadUs'] as int;
    starts++;
    return true;
  }

  @override
  Future<int> stop({int timelineUs = 0}) async {
    stopAt = timelineUs;
    stops++;
    return 1;
  }
}

class FixtureApi extends DiscordApi {
  FixtureApi() : super('fixture');
  @override
  Future<void> beforeIdentify() async {}
  late WebSocket socket;
  bool extraServer = false;
  bool changed = false;
  String endpoint = 'local.discord.media:443';
  final messages = <String>[];
  final received = <Json>[];
  @override
  Future<({String id, String owner})> identity() async =>
      (id: '99', owner: '10');
  @override
  Future<Json> request(String path, {String method = 'GET', Json? body}) async {
    messages.add(method);
    return {'id': '5'};
  }

  void emit(String event, Json data) =>
      socket.add(jsonEncode({'op': 0, 't': event, 'd': data}));
  @override
  Future<WebSocket> openGateway() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      socket = await WebSocketTransformer.upgrade(r);
      await server.close();
      socket.listen((frame) {
        final payload = jsonDecode(frame as String) as Json;
        received.add(payload);
        if (payload['op'] == 2) {
          emit('READY', {
            'user': {'id': '99'},
            'guilds': [
              {'id': '100'},
              if (extraServer) {'id': '200'},
            ],
          });
          if (extraServer) {
            emit('GUILD_CREATE', {'id': '200', 'voice_states': <Json>[]});
          }
          final snapshot = guild();
          if (changed) (snapshot['voice_states'] as List).removeLast();
          emit('GUILD_CREATE', snapshot);
        } else if (payload['op'] == 4 && payload['d']['channel_id'] != null) {
          expect(messages.last, 'POST');
          expect(payload['d']['self_mute'], true);
          expect(payload['d']['channel_id'], '7');
          emit('VOICE_SERVER_UPDATE', {
            'guild_id': '100',
            'endpoint': endpoint,
            'token': 'fixture',
          });
          emit('VOICE_STATE_UPDATE', {
            'guild_id': '100',
            'channel_id': '7',
            'user_id': '99',
            'session_id': 'test',
          });
        }
      });
      socket.add(
        jsonEncode({
          'op': 10,
          'd': {'heartbeat_interval': 40000},
        }),
      );
    });
    return WebSocket.connect('ws://127.0.0.1:${server.port}');
  }
}

Future<void> until(bool Function() done) async {
  for (var i = 0; i < 150 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue);
}

void main() {
  for (final action in ['resume', 'leave', 'stop', 'native']) {
    test('discovery racing game start and interrupted call: $action', () async {
      final dir = await Directory.systemTemp.createTemp('voice-test');
      addTearDown(() => dir.delete(recursive: true));
      final api = FixtureApi();
      final engine = Engine();
      final voice = VoiceController(
        engine: engine,
        apiFactory: (_) => api,
        vaultFactory: () async => MemorySecrets(),
        documents: () async => dir,
        retryDelay: const Duration(milliseconds: 150),
      );
      await voice.connect('fixture');
      voice.include(true);
      voice.prepareGame('fixture');
      voice.gameStarted();
      await until(() => engine.starts == 1);
      expect(voice.calls.keys, ['7']);
      api.emit('VOICE_SERVER_UPDATE', {
        'guild_id': '100',
        'endpoint': api.endpoint,
        'token': 'fixture',
      });
      api.changed = action == 'leave';
      if (action == 'native') {
        engine.state = -1;
      } else {
        api.socket.add(jsonEncode({'op': 7, 'd': null}));
      }
      await until(() => engine.stops == 1 && !voice.saving);
      engine.state = 3;
      if (action == 'stop') voice.gameStopped();
      if (action == 'resume' || action == 'native') {
        await until(() => engine.starts == 2);
        expect(api.messages, ['POST', 'PATCH', 'POST']);
        expect(engine.lead, greaterThan(100000));
      } else {
        if (action == 'leave') {
          await until(() => voice.status.contains('call changed'));
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(engine.starts, 1);
        expect(api.messages, ['POST', 'PATCH']);
      }
      voice.gameStopped();
      await until(() => !voice.saving);
    });
  }

  test('discovery never posts and joining skips an unrelated server', () async {
    final api = FixtureApi()..extraServer = true;
    final scan = DiscordCall(api, fail)..discoverOnly = true;
    await scan.join();
    expect(scan.choices.keys, ['7']);
    expect(api.messages, isEmpty);
    expect(api.received.where((e) => e['op'] == 4), isEmpty);
    scan.close();
    final call = DiscordCall(api, fail);
    addTearDown(call.close);
    api.endpoint = 'c-lhr09-12345678.discord.media:2083/1234';
    final config = await call.join();
    expect(config['endpoint'], api.endpoint);
    expect(call.room!.guild, '100');
    api.emit('GUILD_DELETE', {'id': '200'});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(api.messages, ['POST']);
  });
  test('stale channel selection never joins a different call', () async {
    final api = FixtureApi();
    final call = DiscordCall(api, fail)..preferredChannel = '500';
    addTearDown(call.close);
    await expectLater(call.join(), throwsA(isA<VoiceFailure>()));
    expect(api.messages, isEmpty);
  });
  test(
    'Personal bot must be able to connect and announce recording before joining',
    () {
      final data = guild();
      data['members'] = [
        {
          'user': {'id': '99', 'bot': true},
          'roles': [],
        },
      ];
      final rules = data['channels'][0]['permission_overwrites'] as List;
      expect(
        () => VoiceRoom.select(data, '10', '99'),
        throwsA(
          isA<VoiceFailure>().having(
            (e) => e.message,
            'message',
            contains('send messages'),
          ),
        ),
      );
      rules.add(<String, dynamic>{
        'id': '99',
        'type': 1,
        'allow': '2048',
        'deny': '1048576',
      });
      expect(
        () => VoiceRoom.select(data, '10', '99'),
        throwsA(
          isA<VoiceFailure>().having(
            (e) => e.message,
            'message',
            contains('connect'),
          ),
        ),
      );
      rules.clear();
      rules.add(<String, dynamic>{
        'id': '99',
        'type': 1,
        'allow': '1051648',
        'deny': '0',
      });
      expect(VoiceRoom.select(data, '10', '99').channel, '7');
    },
  );
  test(
    'requires the bot owner, an ordinary voice channel and known human participants',
    () {
      expect(VoiceRoom.select(guild(), '10', '99').members, {'10', '20'});
      expect(
        () => VoiceRoom.select(guild(), '30', '99'),
        throwsA(isA<VoiceFailure>()),
      );
      for (final change in <void Function(Json)>[
        (g) => g['channels'][0]['type'] = 13,
        (g) => g['voice_states'][1]['member'] = null,
        (g) => g['voice_states'][1]['member']['user']['bot'] = true,
        (g) => g['channels'][0]['permission_overwrites'].add(<String, dynamic>{
          'type': 1,
          'id': '10',
          'deny': '1048576',
          'allow': '0',
        }),
      ]) {
        final data = guild();
        change(data);
        expect(
          () => VoiceRoom.select(data, '10', '99'),
          throwsA(isA<VoiceFailure>()),
        );
      }
    },
  );
  test(
    'game start joins once, owner leaving stops, next game can record again',
    () async {
      final dir = await Directory.systemTemp.createTemp('studio-voice-qa-');
      addTearDown(() => dir.delete(recursive: true));
      final api = FixtureApi();
      final vault = MemorySecrets();
      final engine = Engine();
      final voice = VoiceController(
        engine: engine,
        apiFactory: (_) => api,
        vaultFactory: () async => vault,
        documents: () async => dir,
      );
      await voice.connect('fixture');
      expect(voice.connected, isTrue);
      voice.prepareGame('session');
      voice.gameStarted();
      voice.captureStarted('stale', DateTime.utc(2000));
      voice.captureStarted(
        'session',
        DateTime.now().subtract(const Duration(minutes: 11)),
      );
      voice.gameStarted();
      expect(voice.active, isFalse);
      voice.include(true);
      voice.gameStarted();
      await until(() => engine.starts == 1);
      expect(engine.lead, inInclusiveRange(660000000, 665000000));
      api.emit('VOICE_STATE_UPDATE', {
        'guild_id': '100',
        'channel_id': null,
        'user_id': '10',
      });
      await until(() => engine.stops == 1);
      expect(engine.stopAt, greaterThanOrEqualTo(engine.lead!));
      expect(api.messages, ['POST', 'PATCH']);
      voice.gameStopped();
      voice.gameStarted();
      await until(() => engine.starts == 2);
      voice.gameStopped();
      await until(() => engine.stops == 2);
      await voice.forget();
      expect(vault.value, isNull);
    },
  );
  test(
    'ignore cosmetic gateway updates, stop for permission changes and support retry',
    () async {
      final dir = await Directory.systemTemp.createTemp('studio-discord-qa-');
      addTearDown(() => dir.delete(recursive: true));
      final api = FixtureApi();
      final engine = Engine();
      final voice = VoiceController(
        engine: engine,
        apiFactory: (_) => api,
        vaultFactory: () async => MemorySecrets(),
        documents: () async => dir,
      );
      await voice.connect('fixture');
      voice.prepareGame('session');
      voice.gameStarted();
      voice.include(true);
      await until(() => engine.starts == 1);
      expect(voice.canRetry, isFalse);
      api.emit('CHANNEL_UPDATE', {
        'guild_id': '100',
        'id': '7',
        'type': 2,
        'name': 'renamed',
        'permission_overwrites': [],
      });
      api.emit('GUILD_ROLE_UPDATE', {
        'guild_id': '100',
        'role': {'id': '100', 'permissions': '1049600', 'color': 100},
      });
      // Request a heartbeat as an ordered barrier after the two gateway events.
      api.socket.add(jsonEncode({'op': 1, 'd': null}));
      await until(() => api.received.any((p) => p['op'] == 1));
      expect(engine.stops, 0);
      api.emit('CHANNEL_UPDATE', {
        'guild_id': '100',
        'id': '7',
        'type': 2,
        'permission_overwrites': [
          {'type': 1, 'id': '10', 'deny': '1048576', 'allow': '0'},
        ],
      });
      await until(() => voice.canRetry);
      expect(voice.status, contains('permissions changed'));
      expect(engine.stops, 1);
      await voice.begin(game: true);
      expect(engine.starts, 2);
      api.emit('GUILD_ROLE_UPDATE', {
        'guild_id': '100',
        'role': {'id': '100', 'permissions': '0'},
      });
      await until(() => voice.canRetry);
      expect(engine.stops, 2);
      voice.gameStopped();
      expect(voice.canRetry, isFalse);
      await voice.forget();
    },
  );
  testWidgets('setup in Settings and a single opt-in switch on Record', (
    tester,
  ) async {
    final vault = MemorySecrets();
    final voice = VoiceController(
      engine: Engine(),
      apiFactory: (_) => FixtureApi(),
      vaultFactory: () async => vault,
    );
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: VoicePanel(voice, settings: true))),
    );
    await tester.tap(find.text('Discord voices'));
    await tester.pumpAndSettle();
    expect(find.textContaining('pairing'), findsNothing);
    await tester.enterText(find.byType(TextField), 'fixture');
    await tester.tap(find.text('Connect Discord'));
    await tester.pumpAndSettle();
    expect(find.text('Record voices'), findsOneWidget);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: VoicePanel(voice))),
    );
    await tester.pumpAndSettle();
    expect(find.text('Include Discord voices'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });
}
