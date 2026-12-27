import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/playback.dart';
import 'package:video_player/video_player.dart';

// Test-only player acknowledgements exercise widget/controller ownership. The
// actual video_player native backends and device decoding remain physical checks.
void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  late File first, second;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-playback-lifecycle-');
    first = await File(p.join(root.path, 'first.mp4')).writeAsBytes([1, 2, 3]);
    second = await File(
      p.join(root.path, 'second.mp4'),
    ).writeAsBytes([4, 5, 6]);
  });
  tearDown(() async => root.delete(recursive: true));

  testWidgets(
    'bounded clip follows gameplay with optional call audio and restores volume across gaps',
    (tester) async {
      final calls = <bool>[];
      final game = _Player(first), voice = _Player(second);
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackPage(
            title: 'Moment',
            parts: [PlaybackPart(first.path, const Duration(seconds: 20))],
            autoPlay: true,
            from: const Duration(seconds: 4),
            until: const Duration(seconds: 12),
            controllerFactory: (file) => file.path == first.path ? game : voice,
            voices: (preview) async {
              calls.add(preview);
              return [
                {
                  'path': preview ? 'preview' : second.path,
                  'durationUs': 7000000,
                  'offsetUs': 2000000,
                },
                {'path': null, 'durationUs': 13000000, 'offsetUs': 0},
              ];
            },
          ),
        ),
      );
      await _settle(tester, () => _ready(tester));
      expect(calls, [true]);
      expect(game.value.position, const Duration(seconds: 4));
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.min, 4000);
      expect(slider.max, 12000);
      expect(find.textContaining('marked sections'), findsOneWidget);
      await tester.tap(find.text('Voices'));
      await _settle(tester, () => voice.value.isPlaying);
      expect(calls, [true, false]);
      expect(voice.value.position, const Duration(seconds: 6));
      expect(game.value.volume, .15);
      await game.setPlaybackSpeed(2);
      await _settle(tester, () => voice.value.playbackSpeed == 2);
      await game.pause();
      await _settle(tester, () => !voice.value.isPlaying);
      await game.play();
      await _settle(tester, () => voice.value.isPlaying);
      slider.onChanged!(9000);
      await _settle(
        tester,
        () => !voice.value.isPlaying && game.value.volume == 1,
      );
      slider.onChanged!(5000);
      await _settle(tester, () => voice.value.isPlaying);
      expect(voice.value.position, const Duration(seconds: 7));
      await tester.tap(find.text('Voices'));
      await _settle(
        tester,
        () => voice.disposals == 1 && game.value.volume == 1,
      );
      game.value = game.value.copyWith(position: const Duration(seconds: 12));
      await _settle(tester, () => !game.value.isPlaying);
      expect(game.value.position, const Duration(seconds: 12));
    },
  );

  for (final cancel in [true, false]) {
    testWidgets('voice startup holds video, cancel = $cancel', (tester) async {
      final game = _Player(first),
          voice = _Player(second)..initialization = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackPage(
            title: 'Recording',
            autoPlay: true,
            parts: [PlaybackPart(first.path, const Duration(seconds: 20))],
            controllerFactory: (file) => file.path == first.path ? game : voice,
            voices: (preview) async => [
              {'path': second.path, 'durationUs': 20000000, 'offsetUs': 0},
            ],
          ),
        ),
      );
      await _settle(tester, () => _ready(tester));
      await tester.tap(find.text('Voices'));
      await _settle(tester, () => voice.initializations == 1);
      expect(game.value.isPlaying, isFalse);
      expect(find.textContaining('Loading voices'), findsOneWidget);
      if (cancel) {
        await tester.tap(find.text('Turn off voices'));
        await _settle(tester, () => game.value.isPlaying);
        expect(game.value.volume, 1);
      }
      voice.initialization!.complete();
      await tester.pump();
      if (cancel) {
        expect(voice.plays, 0);
        expect(game.value.isPlaying, isTrue);
      } else {
        await _settle(
          tester,
          () => voice.value.isPlaying && game.value.isPlaying,
        );
        expect(game.value.volume, .15);
        voice.value = voice.value.copyWith(isBuffering: true);
        await _settle(tester, () => !game.value.isPlaying);
        voice.value = voice.value.copyWith(isBuffering: false);
        await _settle(tester, () => game.value.isPlaying);
        await tester.tap(find.byTooltip('Pause'));
        await _settle(tester, () => !game.value.isPlaying);
        await tester.tap(find.text('Voices'));
        await tester.pump();
        expect(game.value.isPlaying, isFalse);
      }
    });
  }

  testWidgets('failure to open call audio waits for opt-out', (tester) async {
    final game = _Player(first), voice = _Player(second)..failInitialize = true;
    await tester.pumpWidget(
      MaterialApp(
        home: PlaybackPage(
          title: 'Recording',
          autoPlay: true,
          parts: [PlaybackPart(first.path, const Duration(seconds: 20))],
          controllerFactory: (file) => file.path == first.path ? game : voice,
          voices: (preview) async => [
            {'path': second.path, 'durationUs': 20000000, 'offsetUs': 0},
          ],
        ),
      ),
    );
    await _settle(tester, () => _ready(tester));
    await tester.tap(find.text('Voices'));
    await _settle(
      tester,
      () => find.text('Retry voices').evaluate().isNotEmpty,
    );
    expect(game.value.isPlaying, isFalse);
    await tester.tap(find.text('Turn off voices'));
    await _settle(tester, () => game.value.isPlaying);
    expect(game.value.volume, 1);
    expect(voice.disposals, 1);
  });

  testWidgets(
    'iPad hold boosts across parts and releases on lift or cancellation',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        final players = <_Player>[];
        await _mount(
          tester,
          [
            PlaybackPart(first.path, const Duration(hours: 2)),
            PlaybackPart(second.path, const Duration(hours: 2)),
          ],
          (file) {
            final player = _Player(file);
            players.add(player);
            return player;
          },
        );
        await _settle(tester, () => _ready(tester));
        final edge = find.byKey(const ValueKey('playback-boost'));
        final point = tester.getCenter(edge);
        await tester.longPressAt(point);
        expect(players.first.rates, isEmpty);
        await tester.tap(find.byTooltip('Play'));
        await _settle(tester, () => players.first.value.isPlaying);
        await tester.tapAt(point);
        expect(players.first.rates, isEmpty);
        Future<TestGesture> hold() async {
          final gesture = await tester.startGesture(point);
          await tester.pump(const Duration(milliseconds: 650));
          await tester.pump();
          return gesture;
        }

        final gesture = await hold();
        expect(players.first.rates, [2]);
        await gesture.moveBy(const Offset(60, 0));
        await tester.pump();
        expect(players.first.rates, [2, 2.5]);
        players.first.value = players.first.value.copyWith(
          isCompleted: true,
          position: players.first.value.duration,
        );
        await _settle(
          tester,
          () => players.length == 2 && players.last.rates.isNotEmpty,
        );
        expect(players.last.rates, [2.5]);
        await gesture.up();
        await tester.pump();
        expect(players.last.rates.last, 1);
        final cancelled = await hold();
        expect(players.last.rates.last, 2);
        await cancelled.cancel();
        await tester.pump();
        expect(players.last.rates.last, 1);
        final scrub = await hold();
        tester.widget<Slider>(find.byType(Slider)).onChangeStart!(0);
        await tester.pump();
        expect(players.last.rates.last, 1);
        await scrub.up();
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  for (final failure in ['initialize', 'seek']) {
    testWidgets(
      'failed $failure releases the unowned player and offers a real retry',
      (tester) async {
        final players = <_Player>[];
        await _mount(
          tester,
          [PlaybackPart(first.path, const Duration(hours: 2))],
          (file) {
            final player = _Player(file)
              ..failInitialize = players.isEmpty && failure == 'initialize'
              ..failSeek = players.isEmpty && failure == 'seek';
            players.add(player);
            return player;
          },
        );
        await _settle(
          tester,
          () => players.isNotEmpty && players.first.disposals == 1,
        );
        expect(
          find.textContaining('Your saved footage has been kept'),
          findsOneWidget,
        );
        expect(find.textContaining('TEST_ONLY_PRIVATE_DETAIL'), findsNothing);
        expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
        await tester.tap(find.byTooltip('Try playback again'));
        await _settle(tester, () => players.length == 2 && _ready(tester));
        expect(players.first.disposals, 1);
        expect(players.last.disposals, 0);
        expect(tester.takeException(), isNull);
        expect(await first.readAsBytes(), [1, 2, 3]);
        await tester.pumpWidget(const SizedBox.shrink());
        await _settle(tester, () => players.last.disposals == 1);
      },
    );
  }

  testWidgets(
    'a late initialization after leaving the page is disposed without playing',
    (tester) async {
      final initialized = Completer<void>();
      _Player? player;
      await _mount(tester, [
        PlaybackPart(first.path, const Duration(hours: 2)),
      ], (file) => player = _Player(file)..initialization = initialized);
      await _settle(tester, () => player?.initializations == 1);
      await tester.pumpWidget(const SizedBox.shrink());
      initialized.complete();
      await _settle(tester, () => player?.disposals == 1);
      expect(player!.plays, 0);
      expect(player!.seeks, 0);
      expect(tester.takeException(), isNull);
      expect(await first.readAsBytes(), [1, 2, 3]);
    },
  );

  testWidgets(
    'play failures are handled and long logical recordings fit narrow large text',
    (tester) async {
      final players = <_Player>[];
      await _mount(
        tester,
        [
          PlaybackPart(first.path, const Duration(hours: 2)),
          PlaybackPart(second.path, const Duration(minutes: 2)),
        ],
        (file) {
          final player = _Player(
            file,
            duration: file.path == first.path
                ? const Duration(hours: 2)
                : const Duration(minutes: 2),
          );
          players.add(player);
          return player;
        },
      );
      await _settle(
        tester,
        () =>
            players.isNotEmpty &&
            tester.widget<Slider>(find.byType(Slider)).onChanged != null,
      );
      expect(find.text('2:02:00'), findsOneWidget);
      expect(tester.takeException(), isNull);
      players.first.failPlay = true;
      await tester.tap(find.byTooltip('Play'));
      await _settle(
        tester,
        () => find.byTooltip('Try playback again').evaluate().isNotEmpty,
      );
      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('The saved recording is unchanged'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Try playback again'));
      await _settle(tester, () => players.length == 2 && _ready(tester));
      expect(players.first.disposals, 1);
      players.last.value = players.last.value.copyWith(
        isCompleted: true,
        position: players.last.value.duration,
      );
      await _settle(
        tester,
        () => players.length == 3 && players.last.plays == 1,
      );
      expect(players[1].disposals, 1);
      expect(players.last.dataSource, contains('second.mp4'));
      expect(find.text('2:02:00'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(await first.readAsBytes(), [1, 2, 3]);
      expect(await second.readAsBytes(), [4, 5, 6]);
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, () => players.last.disposals == 1);
    },
  );

  testWidgets('the player reports preparation and serializes Play taps', (
    tester,
  ) async {
    final prepared = Completer<String?>();
    final playAcknowledged = Completer<void>();
    var preparations = 0;
    var currentAtPrepare = false;
    _Player? player;
    await _mount(
      tester,
      [PlaybackPart(first.path, const Duration(hours: 2))],
      (file) {
        final pending = _Player(file)..playAcknowledgement = playAcknowledged;
        player = pending;
        return pending;
      },
      prepare: (isCurrent) {
        currentAtPrepare = isCurrent();
        preparations++;
        return prepared.future;
      },
    );
    expect(find.text('Checking recording parts…'), findsOneWidget);
    expect(player, isNull);
    prepared.complete(null);
    await _settle(
      tester,
      () =>
          _ready(tester) ||
          find.byTooltip('Try playback again').evaluate().isNotEmpty,
    );
    expect(
      player,
      isNotNull,
      reason: 'Preparation must finish and open the saved file.',
    );
    expect(_ready(tester), isTrue);
    final playButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Play',
    );
    final play = tester.widget<IconButton>(playButton).onPressed!;
    play();
    play();
    await tester.pump();
    expect(player!.plays, 1);
    expect(tester.widget<IconButton>(playButton).onPressed, isNull);
    playAcknowledged.complete();
    await _settle(tester, () => find.byTooltip('Pause').evaluate().isNotEmpty);
    expect(preparations, 1);
    expect(currentAtPrepare, isTrue);
  });

  testWidgets('seeking cannot jump over a part removed after opening', (
    tester,
  ) async {
    final third = await File(
      p.join(root.path, 'third.mp4'),
    ).writeAsBytes([7, 8]);
    final players = <_Player>[];
    await _mount(
      tester,
      [
        for (final file in [first, second, third])
          PlaybackPart(file.path, const Duration(seconds: 5)),
      ],
      (file) {
        final player = _Player(file, duration: const Duration(seconds: 5));
        players.add(player);
        return player;
      },
    );
    await _settle(tester, () => _ready(tester));
    await second.delete();
    tester.widget<Slider>(find.byType(Slider)).onChanged!(12000);
    await _settle(
      tester,
      () => find.textContaining('Part 2 is missing.').evaluate().isNotEmpty,
    );
    expect(players, hasLength(1));
    expect(_ready(tester), isFalse);
    await second.writeAsBytes([4, 5, 6]);
    await tester.tap(find.byTooltip('Try playback again'));
    await _settle(tester, () => players.length == 2 && _ready(tester));
    expect(players.last.dataSource, contains('third.mp4'));
    expect(players.last.value.position, const Duration(seconds: 2));
  });
}

Future<void> _mount(
  WidgetTester tester,
  List<PlaybackPart> parts,
  VideoPlayerController Function(File) factory, {
  Future<String?> Function(bool Function())? prepare,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
        child: child!,
      ),
      home: PlaybackPage(
        title: 'Shared gameplay recording',
        parts: parts,
        controllerFactory: factory,
        prepare: prepare,
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester, bool Function() complete) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!complete()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('The test player did not settle.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await tester.pump();
  }
  await tester.pump();
}

bool _ready(WidgetTester tester) =>
    find.byType(Slider).evaluate().isNotEmpty &&
    tester.widget<Slider>(find.byType(Slider)).onChanged != null;

final class _Player extends VideoPlayerController {
  _Player(super.file, {this.duration = const Duration(hours: 2)})
    : super.file();
  final Duration duration;
  Completer<void>? initialization, playAcknowledgement;
  bool failInitialize = false, failSeek = false, failPlay = false;
  final rates = <double>[];
  @override
  Future<void> setPlaybackSpeed(double speed) async {
    rates.add(speed);
    value = value.copyWith(playbackSpeed: speed);
  }

  @override
  Future<void> setVolume(double volume) async {
    value = value.copyWith(volume: volume);
  }

  int initializations = 0, disposals = 0, plays = 0, seeks = 0;
  @override
  Future<void> initialize() async {
    initializations++;
    await initialization?.future;
    if (failInitialize) throw StateError('TEST_ONLY_PRIVATE_DETAIL');
    value = VideoPlayerValue(
      duration: duration,
      size: const Size(16, 9),
      isInitialized: true,
    );
  }

  @override
  Future<void> seekTo(Duration position) async {
    seeks++;
    if (failSeek) throw StateError('TEST_ONLY_PRIVATE_DETAIL');
    value = value.copyWith(position: position);
  }

  @override
  Future<void> play() async {
    plays++;
    await playAcknowledgement?.future;
    if (failPlay) throw StateError('TEST_ONLY_PRIVATE_DETAIL');
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}
