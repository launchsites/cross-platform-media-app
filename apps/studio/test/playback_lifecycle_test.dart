import 'dart:async';
import 'dart:io';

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
}

Future<void> _mount(
  WidgetTester tester,
  List<PlaybackPart> parts,
  VideoPlayerController Function(File) factory,
) async {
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
  Completer<void>? initialization;
  bool failInitialize = false, failSeek = false, failPlay = false;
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
