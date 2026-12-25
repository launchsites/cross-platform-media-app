import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/playback.dart';
import 'package:video_player/video_player.dart';

const _length = Duration(minutes: 5);
const _parts = [
  PlaybackPart('http://127.0.0.1:11000/first', _length),
  PlaybackPart('http://127.0.0.1:11000/second', _length),
  PlaybackPart('http://127.0.0.1:11000/last', _length),
];

void main() {
  testWidgets(
    'transport controls stay centred across the hour and stacked skips',
    (tester) async {
      final video = _Fake(Uri.parse(_parts.first.path), null);
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackPage(
            title: 'Recording',
            parts: [PlaybackPart(_parts.first.path, const Duration(hours: 2))],
            controllerFactory: (_) => video,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final middle = tester.getCenter(find.byType(Scaffold)).dx;
      List<double> positions() => [
        for (final label in ['Back 10 seconds', 'Pause', 'Forward 10 seconds'])
          tester.getCenter(find.byTooltip(label)).dx,
      ];
      final initial = positions();
      expect(initial[1], middle);
      final slider = tester.widget<Slider>(find.byType(Slider));
      slider.onChangeStart!(0);
      for (final time in [3601000.0, 3599000.0, 3000000.0]) {
        slider.onChanged!(time);
        await tester.pump();
        expect(positions(), initial);
      }
      slider.onChangeEnd!(3000000);
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byTooltip('Back 10 seconds'));
      await tester.pump();
      expect(positions(), initial);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'holding without moving cancels and sliding up restores the whole timeline',
    (tester) async {
      final players = <_Fake>[];
      final jumps = <(int, Duration)>[];
      await _mount(tester, players, jumps: jumps);
      players.single.value = players.single.value.copyWith(
        position: const Duration(seconds: 180),
      );
      await tester.pump();
      final rect = tester.getRect(find.byType(Slider));
      final track = rect.width - 48;
      final touch = Offset(rect.left + 24 + .2 * track, rect.center.dy);
      final still = await tester.startGesture(touch);
      await tester.pump(const Duration(milliseconds: 420));
      await still.up();
      await tester.pump();
      expect(jumps, isEmpty);
      final g = await tester.startGesture(touch);
      await tester.pump(const Duration(milliseconds: 420));
      await g.moveBy(Offset(track / 3, -120));
      await tester.pump();
      expect(find.textContaining('Fine seeking'), findsNothing);
      await g.up();
      await tester.pump();
      expect(jumps.single, (1, const Duration(seconds: 180)));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('rapid skips stack across a boundary in both directions', (
    tester,
  ) async {
    final players = <_Fake>[];
    final jumps = <(int, Duration)>[];
    await _mount(tester, players, jumps: jumps);
    players.single.value = players.single.value.copyWith(
      position: const Duration(seconds: 280),
    );
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byTooltip('Forward 10 seconds'));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(jumps, isEmpty);
    expect(find.textContaining('+40s'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 321));
    await tester.pump();
    expect(jumps, [(1, const Duration(seconds: 20))]);
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byTooltip('Back 10 seconds'));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pump(const Duration(milliseconds: 321));
    await tester.pump();
    expect(jumps.last, (0, const Duration(seconds: 280)));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a second skip while seeking uses the outstanding target', (
    tester,
  ) async {
    final players = <_Fake>[];
    final jumps = <(int, Duration)>[];
    await _mount(tester, players, jumps: jumps);
    final gate = Completer<void>();
    players.first.seekGate = gate;
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Forward 10 seconds'));
      await tester.pump(const Duration(milliseconds: 360));
    }
    expect(jumps.length, 1);
    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(jumps.last, (0, const Duration(seconds: 20)));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('near misses stay put and a long hold gives fine control', (
    tester,
  ) async {
    final players = <_Fake>[];
    final jumps = <(int, Duration)>[];
    await _mount(tester, players, jumps: jumps);
    players.single.value = players.single.value.copyWith(
      position: const Duration(seconds: 180),
    );
    await tester.pump();
    final rect = tester.getRect(find.byType(Slider));
    final track = rect.width - 48;
    final touch = Offset(rect.left + 24 + .2 * track + 16, rect.center.dy);
    await tester.tapAt(touch);
    await tester.pump();
    expect(jumps, isEmpty);
    final g = await tester.startGesture(touch);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('Fine seeking'), findsOneWidget);
    await g.moveBy(Offset(track / 8, 0));
    await tester.pump();
    expect(jumps, isEmpty);
    await g.up();
    await tester.pump();
    expect(jumps.single, (0, const Duration(seconds: 210)));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'a stalled same-part seek gives feedback and can retry at the requested spot',
    (tester) async {
      final players = <_Fake>[];
      await _mount(tester, players);
      final gate = Completer<void>();
      players.first.seekGate = gate;
      tester.widget<Slider>(find.byType(Slider)).onChanged!(35000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 13));
      await tester.pump();
      expect(find.byTooltip('Try playback again'), findsOneWidget);
      await tester.tap(find.byTooltip('Try playback again'));
      await tester.pump();
      await tester.pump();
      expect(players.last.value.position, const Duration(seconds: 35));
      gate.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('only a numeric loopback range server is a valid network source', () {
    expect(_parts.first.loopback?.host, '127.0.0.1');
    expect(const PlaybackPart('/local.mp4', _length).loopback, isNull);
    for (final path in [
      'https://example.com/a',
      'http://127.0.0.1:9000@example.com/a',
      'http://localhost:1234/a',
    ]) {
      expect(() => PlaybackPart(path, _length).loopback, throwsArgumentError);
    }
  });

  testWidgets('cover stays visible and loading indicator waits two seconds', (
    tester,
  ) async {
    final gate = Completer<void>();
    final players = <_Fake>[];
    await _mount(tester, players, gate: gate);
    await tester.pump(const Duration(milliseconds: 1999));
    expect(find.text('Poster'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    gate.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('Poster'), findsNothing);
    expect(find.byTooltip('Pause'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(players.single.disposals, 1);
  });

  testWidgets(
    'prepares a single silent successor and promotes it at the join',
    (tester) async {
      final players = <_Fake>[];
      await _mount(tester, players);
      final first = players.single;
      first.value = first.value.copyWith(
        position: const Duration(seconds: 280),
      );
      expect(players.length, 1);
      for (var t = 290; t < 300; t++) {
        first.value = first.value.copyWith(position: Duration(seconds: t));
        await tester.pump();
      }
      expect(players.length, 2);
      expect(players.last.value.isPlaying, isFalse);
      first.value = first.value.copyWith(
        position: _length,
        isCompleted: true,
        isPlaying: false,
      );
      await tester.pump();
      await tester.pump();
      expect(first.disposals, 1);
      expect(players.length, 2);
      expect(players.last.value.isPlaying, isTrue);
      expect(find.text('05:00'), findsOneWidget);
      players.last.value = players.last.value.copyWith(
        position: const Duration(seconds: 299),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      expect(players.length, 3);
      expect(players.map((p) => p.disposals), [1, 1, 1]);
    },
  );

  testWidgets('retries from the last good position after a network failure', (
    tester,
  ) async {
    final players = <_Fake>[];
    await _mount(tester, players);
    players.single.value = players.single.value.copyWith(
      position: const Duration(seconds: 80),
    );
    players.single.value = VideoPlayerValue.erroneous('private error');
    await tester.pump();
    expect(find.textContaining('private error'), findsNothing);
    await tester.tap(find.byTooltip('Try playback again'));
    await tester.pump();
    await tester.pump();
    expect(players.last.value.position, const Duration(seconds: 80));
    expect(players.last.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(players.map((p) => p.disposals), [1, 1]);
  });

  testWidgets(
    'drag previews are throttled, only release seeks, unused standby closes',
    (tester) async {
      final jumps = <(int, Duration)>[];
      final previews = <(int, Duration)>[];
      final players = <_Fake>[];
      await _mount(tester, players, jumps: jumps, previews: previews);
      players.single.value = players.single.value.copyWith(
        position: const Duration(seconds: 299),
      );
      await tester.pump();
      final slider = tester.widget<Slider>(find.byType(Slider));
      slider.onChangeStart!(299000);
      for (var i = 0; i < 50; i++) {
        slider.onChanged!(615000.0 + i * 1000);
      }
      await tester.pump(const Duration(milliseconds: 179));
      expect(jumps, isEmpty);
      expect(previews, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(previews, [(2, const Duration(minutes: 1))]);
      slider.onChangeEnd!(664000);
      await tester.pump();
      await tester.pump();
      expect(jumps, [(2, const Duration(seconds: 64))]);
      expect(players.map((p) => p.disposals), [1, 1, 0]);
      expect(players.last.value.position, const Duration(seconds: 64));
      expect(players.last.value.isPlaying, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

Future<void> _mount(
  WidgetTester tester,
  List<_Fake> players, {
  Completer<void>? gate,
  List<(int, Duration)>? jumps,
  List<(int, Duration)>? previews,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: PlaybackPage(
        title: 'Playlist',
        parts: _parts,
        cover: const Text('Poster'),
        onSeekTarget: (part, offset) => jumps?.add((part, offset)),
        scrubImage: (part, offset) async {
          previews?.add((part, offset));
          return null;
        },
        controllerFactory: (file) {
          final player = _Fake(Uri.parse(file.path), gate);
          players.add(player);
          return player;
        },
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

class _Fake extends VideoPlayerController {
  _Fake(super.url, this.gate) : super.networkUrl();
  final Completer<void>? gate;
  Completer<void>? seekGate;
  int disposals = 0;
  @override
  Future<void> initialize() async {
    await gate?.future;
    value = const VideoPlayerValue(
      duration: _length,
      size: Size(16, 9),
      isInitialized: true,
    );
  }

  @override
  Future<void> seekTo(Duration position) async {
    await seekGate?.future;
    if (disposals == 0) value = value.copyWith(position: position);
  }

  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}
