import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/account_connections.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';

// Real SQLite/folder transfer state plus explicit test-only output and TDLib
// protocol acknowledgements. No native capture or network eligibility claim.
void main() {
  late Directory root;
  late WorkspaceController model;
  late _OutputState engine;
  late _BroadcastState stream;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-stream-coordination-');
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final transferDb = TransferDatabase.open(
      p.join(root.path, 'transfers.sqlite'),
    );
    final shared = await Directory(p.join(root.path, 'shared')).create();
    final workspace = WorkspaceRecord(
      id: 'friends',
      name: 'Friends',
      destinationPath: shared.path,
    );
    db.saveWorkspace(workspace);
    engine = _OutputState();
    stream = _BroadcastState(engine);
    model = WorkspaceController()
      ..database = db
      ..transferDatabase = transferDb
      ..support = root
      ..workspace = workspace
      ..recorder = (RecordingController(engine)
        ..phase = CapturePhase.ready
        ..source = _source)
      ..broadcast = stream
      ..broadcastDestinationId = 'selected-destination'
      ..loading = false
      ..transfers = TransferQueue(
        database: transferDb,
        providers: {
          workspace.id: LocalFolderProvider(id: workspace.id, root: shared),
        },
      );
    model.transfers!.start();
  });
  tearDown(() async {
    await model.shutdown();
    model.dispose();
    await root.delete(recursive: true);
  });

  test(
    'Go live recovers an already active native output without toggling it off',
    () async {
      engine.streaming = true; // The service monitor has not observed it yet.
      expect(model.broadcastHealth.active, isFalse);
      await model.toggleBroadcast();
      expect(model.broadcastHealth.active, isTrue);
      expect(model.notice, contains('already running'));
      expect(stream.starts, 0);
      expect(stream.stops, 0);
      expect(engine.streaming, isTrue);
      expect(model.transfers!.holdReason, TransferHoldReason.streamPriority);
    },
  );

  test(
    'a stale Stop streaming action never starts a stream that already ended',
    () async {
      model.broadcastHealth = const BroadcastHealth(
        phase: 'live',
        active: true,
      );
      await model.toggleBroadcast();
      expect(model.broadcastHealth.active, isFalse);
      expect(model.notice, contains('No new stream was started'));
      expect(stream.starts, 0);
      expect(stream.stops, 0);
      expect(engine.streaming, isFalse);
      expect(model.transfers!.holdReason, isNull);
    },
  );

  test(
    'a failed stream start preserves recording and releases background sharing policy',
    () async {
      engine.recording = true;
      model.recorder!.phase = CapturePhase.recording;
      model.recorder!.state = const EngineSnapshot(
        connected: true,
        recording: true,
      );
      stream.failStart = true;
      await expectLater(model.toggleBroadcast(), throwsStateError);
      expect(stream.starts, 1);
      expect(model.streamingBusy, isFalse);
      expect(engine.recording, isTrue);
      expect(engine.recordingStops, 0);
      expect(model.broadcastHealth.active, isFalse);
      expect(model.transfers!.holdReason, isNull);
      stream.failStart = false;
      await model.toggleBroadcast();
      expect(engine.streaming, isTrue);
      await model.toggleBroadcast();
      expect(stream.stops, 1);
      expect(engine.recording, isTrue);
      expect(engine.recordingStops, 0);
    },
  );

  test(
    'capture setup blocks a new livestream and an actual active stream blocks destination edits',
    () async {
      model.busy = true;
      await expectLater(model.toggleBroadcast(), throwsStateError);
      expect(stream.starts, 0);
      model.busy = false;
      engine.streaming = true;
      await expectLater(
        model.configureBroadcast(
          name: 'Changed destination',
          platform: 'custom',
          endpoint: 'rtmps://example.invalid/live',
          key: 'TEST_ONLY_STREAM_KEY',
        ),
        throwsStateError,
      );
      expect(stream.configurations, 0);
      expect(engine.streaming, isTrue);
      expect(model.database!.readSetting('streamDestination'), isNull);
    },
  );

  test(
    'background transfer gating happens before an optional Telegram presence request settles',
    () async {
      final transport = _PresenceTransport();
      final account = await TelegramAccount.open(
        transport: transport,
        configuration: TelegramConfiguration(
          apiId: 12345,
          apiHash: '00000000000000000000000000000000',
          sessionDirectory: Directory(p.join(root.path, 'telegram-test-only')),
          deviceModel: 'Test-only protocol host',
          applicationVersion: 'test',
        ),
        secrets: _TelegramSecrets(),
      );
      model.connections = AccountConnections(
        support: root,
        readSetting: model.database!.readSetting,
        writeSetting: model.database!.writeSetting,
      )..telegram = account;
      expect(model.transfers!.holdReason, isNull);
      final background = model.setForeground(false);
      expect(model.appForeground, isFalse);
      expect(model.transfers!.holdReason, TransferHoldReason.appInactive);
      expect(transport.presence, isNotNull);
      transport.failPresence();
      await background;
      expect(
        model.notice,
        contains('Recording and queued sharing remain safe'),
      );
      expect(model.notice, isNot(contains('TEST_ONLY_PRIVATE_DETAIL')));
      expect(model.transfers!.holdReason, TransferHoldReason.appInactive);
      await account.close();
      // A closed optional account also cannot produce an unhandled lifecycle error.
      await model.setForeground(false);
      expect(model.transfers!.holdReason, TransferHoldReason.appInactive);
    },
  );
}

const _source = CaptureSource(
  id: 'selected-game',
  name: 'Selected game',
  kind: SourceKind.game,
);

final class _OutputState implements RecordingEngine {
  bool recording = false, streaming = false;
  int recordingStops = 0;
  @override
  Stream<EngineEvent> get events => const Stream.empty();
  @override
  bool get supportsStreaming => true;
  @override
  Future<void> connect() async {}
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [_source];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {}
  @override
  Future<EngineSnapshot> snapshot() async => EngineSnapshot(
    connected: true,
    recording: recording,
    streaming: streaming,
  );
  @override
  Future<void> start(String recordingId) async => recording = true;
  @override
  Future<void> stop() async {
    recordingStops++;
    recording = false;
  }

  @override
  Future<void> dispose() async {}
}

final class _BroadcastState implements BroadcastSession {
  _BroadcastState(this.engine);
  final _OutputState engine;
  bool monitoredActive = false, failStart = false;
  int starts = 0, stops = 0, configurations = 0;
  @override
  Stream<BroadcastHealth> get changes => const Stream.empty();
  @override
  Future<void> configure(
    BroadcastDestination destination,
    String streamKey,
  ) async => configurations++;
  @override
  Future<void> restore(String destinationId) async {}
  @override
  Future<void> start() async {
    starts++;
    if (failStart) throw StateError('Test-only stream start failure.');
    monitoredActive = true;
    engine.streaming = true;
  }

  @override
  Future<void> stop() async {
    stops++;
    monitoredActive = false;
    engine.streaming = false;
  }

  @override
  Future<BroadcastHealth> snapshot() async => BroadcastHealth(
    phase: monitoredActive ? 'live' : 'stopped',
    active: monitoredActive,
  );
  @override
  Future<void> dispose() async {}
}

final class _PresenceTransport implements TdJsonTransport {
  final _messages = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );
  Map<String, Object?>? presence;
  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;
  @override
  void send(Map<String, Object?> request) {
    if (request['@type'] == 'setOption') {
      presence = request;
      return;
    }
    _messages.add({
      ...switch (request['@type']) {
        'getOption' => {'@type': 'optionValueString', 'value': '1.8.71'},
        'getAuthorizationState' => {'@type': 'authorizationStateReady'},
        _ => {'@type': 'ok'},
      },
      '@extra': request['@extra'],
    });
  }

  void failPresence() => _messages.add({
    '@type': 'error',
    'code': 503,
    'message': 'TEST_ONLY_PRIVATE_DETAIL',
    '@extra': presence!['@extra'],
  });
  @override
  Future<void> close() async {
    if (!_messages.isClosed) await _messages.close();
  }
}

final class _TelegramSecrets implements TelegramSecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> remove(String key) async => values.remove(key);
}
