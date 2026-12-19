import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/desktop_close.dart';

void main() {
  test(
    'native prevention is installed before a decision can close the app',
    () async {
      final f = _Fixture(recording: true);
      f.choice = DesktopCloseChoice.keepOpen;
      await f.coordinator.install();
      expect(f.log, ['initialize', 'listen', 'prevent:true']);
      await f.coordinator.requestClose();
      expect(f.choices.single.recording, isTrue);
      expect(f.stops, isEmpty);
      expect(f.log, isNot(contains('shutdown')));
      expect(f.window.destroyed, isFalse);
      f.coordinator.dispose();
      expect(f.log.last, 'unlisten');
      expect(f.log, isNot(contains('prevent:false')));
    },
  );

  test(
    'waits for a start acknowledgement before reading actual state',
    () async {
      final f = _Fixture();
      f.busy = true;
      f.choice = DesktopCloseChoice.keepOpen;
      final close = f.coordinator.requestClose();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(f.reads, 0);
      f.recording = true;
      f.busy = false;
      expect(await close, DesktopCloseOutcome.keptOpen);
      expect(f.choices.single.recording, isTrue);
      expect(f.window.destroyed, isFalse);
    },
  );

  test('busy timeout preserves outputs without guessing state', () async {
    final f = _Fixture(recording: true)..busy = true;
    expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
    expect(f.reads, 0);
    expect(f.choices, isEmpty);
    expect(f.recording, isTrue);
    expect(f.stops, isEmpty);
    expect(f.errors.single, contains('still being prepared'));
    expect(f.window.destroyed, isFalse);
  });

  test(
    'stop and save verifies outputs before idle close, drain and destroy',
    () async {
      final f = _Fixture(recording: true, streaming: true);
      f.choice = DesktopCloseChoice.stopAndClose;
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.closed);
      expect(f.stops, ['recording', 'streaming']);
      expect(f.recording, isFalse);
      expect(f.streaming, isFalse);
      expect(
        f.log.where(
          (e) =>
              e.startsWith('stop:') ||
              ['idle-close', 'shutdown', 'destroy'].contains(e),
        ),
        [
          'stop:recording',
          'stop:streaming',
          'idle-close',
          'shutdown',
          'destroy',
        ],
      );
      expect(f.closing, [true, false]);
    },
  );

  test(
    'a failed start with actual idle state needs no background consent',
    () async {
      final f = _Fixture();
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.closed);
      expect(f.choices, isEmpty);
      expect(f.stops, isEmpty);
      expect(f.log, containsAllInOrder(['idle-close', 'shutdown', 'destroy']));
    },
  );

  test(
    'background choice preserves both outputs and explicitly closes UI only',
    () async {
      final f = _Fixture(recording: true, streaming: true);
      f.choice = DesktopCloseChoice.continueInBackground;
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.closed);
      expect(f.stops, isEmpty);
      expect(f.recording, isTrue);
      expect(f.streaming, isTrue);
      expect(f.log, isNot(contains('idle-close')));
      expect(f.log, containsAllInOrder(['shutdown', 'destroy']));
      expect(f.choices, hasLength(1));
    },
  );

  test(
    'a failed recording stop still attempts independent streaming stop',
    () async {
      final f = _Fixture(recording: true, streaming: true);
      f.choice = DesktopCloseChoice.stopAndClose;
      f.recordingStopError = StateError('private technical error');
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.stops, ['recording', 'streaming']);
      expect(f.recording, isTrue);
      expect(f.streaming, isFalse);
      expect(f.log, isNot(contains('shutdown')));
      expect(f.window.destroyed, isFalse);
      expect(f.errors.single, contains('could not be confirmed stopped'));
      expect(f.errors.single, isNot(contains('private technical error')));
    },
  );

  test(
    'a dispatch acknowledgement alone never confirms a recording stopped',
    () async {
      final f = _Fixture(recording: true);
      f.choice = DesktopCloseChoice.stopAndClose;
      f.acknowledgeStopOnly = true;
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.reads, 3);
      expect(f.recording, isTrue);
      expect(f.log, isNot(contains('idle-close')));
      expect(f.window.destroyed, isFalse);
    },
  );

  test(
    'output changes after the dialog require fresh informed consent',
    () async {
      final f = _Fixture(recording: true);
      f.chooseOverride = (state) async {
        if (f.choices.length == 1) {
          f.streaming = true;
          return DesktopCloseChoice.continueInBackground;
        }
        return DesktopCloseChoice.keepOpen;
      };
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.choices, hasLength(2));
      expect(f.choices.first.streaming, isFalse);
      expect(f.choices.last.streaming, isTrue);
      expect(f.log, isNot(contains('shutdown')));
    },
  );

  test(
    'programmatic idle-close choice cannot authorise active output',
    () async {
      final f = _Fixture(recording: true);
      f.choice = DesktopCloseChoice.close;
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.stops, isEmpty);
      expect(f.window.destroyed, isFalse);
    },
  );

  test(
    'duplicate window close events share one decision and shutdown',
    () async {
      final f = _Fixture(recording: true);
      final choice = Completer<DesktopCloseChoice>();
      f.chooseOverride = (_) => choice.future;
      final first = f.coordinator.requestClose();
      final second = f.coordinator.requestClose();
      expect(identical(first, second), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(f.choices, hasLength(1));
      choice.complete(DesktopCloseChoice.continueInBackground);
      expect(await first, DesktopCloseOutcome.closed);
      expect(await second, DesktopCloseOutcome.closed);
      expect(f.log.where((e) => e == 'destroy'), hasLength(1));
      expect(f.log.where((e) => e == 'shutdown'), hasLength(1));
    },
  );

  test(
    'unknown engine state refuses close without exposing diagnostics',
    () async {
      final f = _Fixture();
      f.stateError = StateError('password or stream key must not appear');
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.choices, isEmpty);
      expect(f.errors.single, isNot(contains('stream key')));
      expect(f.window.destroyed, isFalse);
    },
  );

  test(
    'a hung state query is bounded and never forces output shutdown',
    () async {
      final f = _Fixture(recording: true);
      final gate = Completer<DesktopCloseState>();
      f.stateGate = gate;
      expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
      expect(f.stops, isEmpty);
      expect(f.window.destroyed, isFalse);
      gate.complete(const DesktopCloseState(recording: true, streaming: false));
    },
  );

  test('graceful engine refusal retains UI and pending work', () async {
    final f = _Fixture()..idleEngineCanClose = false;
    expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
    expect(f.errors.single, contains('open dialog in OBS'));
    expect(f.errors.single, isNot(contains('is active')));
    expect(f.log, isNot(contains('shutdown')));
    expect(f.window.destroyed, isFalse);
  });

  test('a failed durable shutdown never destroys the window', () async {
    final f = _Fixture();
    f.shutdownError = StateError('write failed');
    expect(await f.coordinator.requestClose(), DesktopCloseOutcome.keptOpen);
    expect(f.log, contains('shutdown'));
    expect(f.window.destroyed, isFalse);
  });

  testWidgets(
    'close decision exposes background and data-retention consequences',
    (tester) async {
      final port = _Window([]);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: DesktopCloseGuard(
            enabled: true,
            window: port,
            callbacks: DesktopCloseCallbacks(
              isBusy: () => false,
              readState: () async => const DesktopCloseState(
                recording: true,
                streaming: false,
                hasPendingTransfers: true,
                exporting: true,
              ),
              stopRecording: () async {},
              stopStreaming: () async {},
              closeIdleEngine: () async => false,
              shutdown: () async {},
            ),
            child: const Scaffold(body: Text('Workspace')),
          ),
        ),
      );
      await tester.pump();
      port.onClose!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Keep open'), findsOneWidget);
      expect(find.text('Continue in background'), findsOneWidget);
      expect(find.text('Stop, save and close'), findsOneWidget);
      expect(find.textContaining('Automatic sharing pauses'), findsOneWidget);
      expect(find.textContaining('Pending jobs remain queued'), findsOneWidget);
      expect(
        find.textContaining('Editing preparation will be cancelled'),
        findsOneWidget,
      );
      expect(
        find.textContaining('original recordings are kept'),
        findsOneWidget,
      );
      await tester.tap(find.text('Keep open'));
      await tester.pumpAndSettle();
      expect(port.destroyed, isFalse);
      expect(find.text('Before you close'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('idle transfer/export close has no misleading output controls', (
    tester,
  ) async {
    final port = _Window([]);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: DesktopCloseGuard(
          enabled: true,
          window: port,
          callbacks: DesktopCloseCallbacks(
            isBusy: () => false,
            readState: () async => const DesktopCloseState(
              recording: false,
              streaming: false,
              hasPendingTransfers: true,
            ),
            stopRecording: () async => fail('No output to stop'),
            stopStreaming: () async => fail('No output to stop'),
            closeIdleEngine: () async => true,
            shutdown: () async {},
          ),
          child: const Scaffold(body: Text('Workspace')),
        ),
      ),
    );
    await tester.pump();
    port.onClose!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Continue in background'), findsNothing);
    expect(find.text('Close app'), findsOneWidget);
    expect(find.text('Keep open'), findsOneWidget);
    await tester.tap(find.text('Close app'));
    await tester.pumpAndSettle();
    expect(port.destroyed, isTrue);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'focused recording controls cannot activate while close checks await',
    (tester) async {
      final port = _Window([]);
      final actualState = Completer<DesktopCloseState>();
      final recordFocus = FocusNode();
      addTearDown(recordFocus.dispose);
      var starts = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: DesktopCloseGuard(
            enabled: true,
            window: port,
            callbacks: DesktopCloseCallbacks(
              isBusy: () => false,
              readState: () => actualState.future,
              stopRecording: () async {},
              stopStreaming: () async {},
              closeIdleEngine: () async => true,
              shutdown: () async {},
            ),
            child: Scaffold(
              body: FilledButton(
                focusNode: recordFocus,
                autofocus: true,
                onPressed: () => starts++,
                child: const Text('Record'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(recordFocus.hasFocus, isTrue);
      port.onClose!();
      await tester.pump();
      expect(recordFocus.hasFocus, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(starts, 0);
      expect(find.text('Before you close'), findsNothing);
      actualState.complete(
        const DesktopCloseState(recording: true, streaming: false),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Keep open'));
      await tester.pumpAndSettle();
      expect(port.destroyed, isFalse);
      expect(starts, 0);
      expect(tester.takeException(), isNull);
    },
  );
}

class _Fixture {
  final log = <String>[];
  final stops = <String>[];
  final errors = <String>[];
  final closing = <bool>[];
  final choices = <DesktopCloseState>[];
  late final _Window window = _Window(log);
  late final DesktopCloseCoordinator coordinator;
  bool recording;
  bool streaming;
  bool busy = false;
  bool acknowledgeStopOnly = false;
  bool idleEngineCanClose = true;
  Object? recordingStopError;
  Object? shutdownError;
  Object? stateError;
  Completer<DesktopCloseState>? stateGate;
  DesktopCloseChoice choice = DesktopCloseChoice.keepOpen;
  Future<DesktopCloseChoice> Function(DesktopCloseState)? chooseOverride;
  int reads = 0;

  _Fixture({this.recording = false, this.streaming = false}) {
    coordinator = DesktopCloseCoordinator(
      window: window,
      busyWait: const Duration(milliseconds: 30),
      stateTimeout: const Duration(milliseconds: 30),
      pollInterval: const Duration(milliseconds: 1),
      callbacks: DesktopCloseCallbacks(
        isBusy: () => busy,
        readState: () async {
          reads++;
          if (stateError != null) throw stateError!;
          if (stateGate != null) return stateGate!.future;
          return DesktopCloseState(recording: recording, streaming: streaming);
        },
        stopRecording: () async {
          stops.add('recording');
          log.add('stop:recording');
          if (recordingStopError != null) throw recordingStopError!;
          if (!acknowledgeStopOnly) recording = false;
        },
        stopStreaming: () async {
          stops.add('streaming');
          log.add('stop:streaming');
          streaming = false;
        },
        closeIdleEngine: () async {
          log.add('idle-close');
          expect(recording || streaming, isFalse);
          return idleEngineCanClose;
        },
        shutdown: () async {
          log.add('shutdown');
          if (shutdownError != null) throw shutdownError!;
        },
        onClosingChanged: closing.add,
      ),
      choose: (state) async {
        choices.add(state);
        return chooseOverride == null ? choice : chooseOverride!(state);
      },
      inform: (message) async => errors.add(message),
    );
  }
}

class _Window implements DesktopWindowPort {
  final List<String> log;
  VoidCallback? onClose;
  bool destroyed = false;
  _Window(this.log);
  @override
  Future<void> initialize() async => log.add('initialize');
  @override
  Future<void> preventClose(bool value) async => log.add('prevent:$value');
  @override
  void listen(VoidCallback callback) {
    log.add('listen');
    onClose = callback;
  }

  @override
  void unlisten() {
    log.add('unlisten');
    onClose = null;
  }

  @override
  Future<void> destroy() async {
    log.add('destroy');
    destroyed = true;
  }
}
