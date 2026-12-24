import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'package:studio_app/console_film.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/capture_guide.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_design_system/studio_design_system.dart';

CaptureSource card(String name) => CaptureSource(
  id: name,
  name: name,
  kind: SourceKind.captureCard,
  formats: const [
    CaptureFormat(index: 0, width: 1920, height: 1080, frameRates: [29.97, 30]),
  ],
);

class _Engine extends AppleRecordingEngine {
  final changes = StreamController<EngineEvent>.broadcast();
  List<CaptureSource> cards = [];
  bool unavailable = false;
  @override
  Stream<EngineEvent> get events => changes.stream;
  @override
  Future<List<CaptureSource>> sources({bool includeTestCameras = false}) async {
    if (unavailable) throw StateError('Discovery unavailable');
    return cards;
  }
}

class _Controller extends WorkspaceController {
  final engine = _Engine();
  int requests = 0;
  bool deny = false;
  _Controller() {
    recorder = RecordingController(engine);
  }
  @override
  Future<void> prepareEquipment() async {
    requests++;
    error = deny ? AppleRecordingEngine.capturePermissionPrompt : null;
    if (deny) return;
    recorder!.phase = CapturePhase.ready;
    await refreshSources();
  }

  @override
  Future<void> refreshSources() async {
    sources = engine.cards;
  }

  @override
  Future<List<CaptureAudioInput>> audioInputs() async => [];
}

void main() {
  late _Controller model;
  Future<void> mount(
    WidgetTester t, {
    bool reduced = false,
    bool permissions = false,
  }) async {
    model = _Controller();
    addTearDown(model.dispose);
    addTearDown(model.engine.changes.close);
    t.view.physicalSize = reduced
        ? const Size(375, 650)
        : const Size(820, 1050);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        theme: StudioTokens.theme(
          Brightness.dark,
        ).copyWith(platform: TargetPlatform.iOS),
        home: MediaQuery(
          data: MediaQueryData(
            disableAnimations: reduced,
            textScaler: TextScaler.linear(reduced ? 1.8 : 1),
          ),
          child: CaptureGuide(
            model: model,
            onClose: () {},
            onFinish: () {},
            startAtPermissions: permissions,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label);
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  testWidgets('Permissions shortcut allows cable help without prompting', (
    t,
  ) async {
    await mount(t, permissions: true);
    expect(find.text('Allow camera and microphone'), findsOneWidget);
    await tap(t, 'Check the cables');
    expect(find.text('What are you playing on?'), findsOneWidget);
    expect(model.requests, 0);
    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    expect(find.text('Allow camera and microphone'), findsOneWidget);
    expect(model.requests, 0);
  });

  testWidgets(
    'USB discovery follows hotplug and never asks for a model or permissions',
    (t) async {
      await mount(t);
      await tap(t, 'Nintendo');
      await tap(t, 'Nintendo Switch');
      await tap(t, 'Regular');
      expect(find.text('What you’ll need'), findsOneWidget);
      await tap(t, 'I have everything');
      String current() => t.widget<ConsoleFilm>(find.byType(ConsoleFilm)).film;
      bool branded() => current().endsWith('U');
      expect(current(), 'usb');
      expect(branded(), isFalse);
      Future<void> plug(List<CaptureSource> cards) async {
        model.engine.cards = cards;
        model.engine.changes.add(const EngineEvent('sourcesChanged'));
        await t.pumpAndSettle();
      }

      await plug([card('UGREEN 257730')]);
      expect(find.text('We found your capture card'), findsOneWidget);
      await plug([]);
      expect(find.text('Connect your iPad'), findsOneWidget);
      expect(branded(), isFalse);
      await plug([card('UGREEN 25773')]);
      expect(current(), 'connected');
      expect(find.text('We found your capture card'), findsOneWidget);
      expect(find.textContaining('UGREEN'), findsNothing);
      await tap(t, 'Done');
      expect(t.widget<ConsoleFilm>(find.byType(ConsoleFilm)).film, 'switch');
      expect(find.byTooltip('Replay'), findsNothing);
      expect(find.byTooltip('Pause animation'), findsNothing);
      await tap(t, 'Done');
      expect(branded(), isTrue);
      expect(find.textContaining('UGREEN'), findsNothing);
      await plug([card('UGREEN 25773'), card('Camera')]);
      expect(branded(), isFalse);
      await plug([card('UGREEN 25773')]);
      model.engine.unavailable = true;
      await plug([]);
      expect(branded(), isFalse);
      await tap(t, 'Done');
      await tap(t, 'Skip this step');
      expect(model.requests, 0);
      model.deny = true;
      await tap(t, 'Allow camera and microphone');
      expect(
        find.textContaining('Turn on Camera and Microphone'),
        findsOneWidget,
      );
      model.deny = false;
      await tap(t, 'Try again');
      expect(find.textContaining('can’t see a capture card'), findsOneWidget);
      model.engine.cards = [card('USB Video')];
      await tap(t, 'Try again');
      expect(find.textContaining('sound input is missing'), findsOneWidget);
      expect(model.canRecord, isFalse);
    },
  );
  testWidgets('Switch Lite avoids unsupported wiring', (t) async {
    await mount(t);
    for (final title in ['Nintendo', 'Nintendo Switch', 'Lite']) {
      await tap(t, title);
    }
    expect(find.text('Switch Lite has no TV output'), findsOneWidget);
    await tap(t, 'Choose another model');
    expect(find.text('OLED'), findsOneWidget);
  });
  for (final pair in {
    'PlayStation': 'PS5',
    'Xbox': 'Xbox Series S',
    'Nintendo': 'Nintendo Switch 2',
    'PC': '',
    'Other': '',
  }.entries) {
    testWidgets('Large text and reduced motion for ${pair.key}', (t) async {
      await mount(t, reduced: true);
      for (final title in [
        pair.key,
        if (pair.value.isNotEmpty) pair.value,
        if (pair.key == 'PlayStation') 'Pro',
        'I have everything',
        'Done',
      ]) {
        await tap(t, title);
      }
      expect(t.widget<ConsoleFilm>(find.byType(ConsoleFilm)).still, isTrue);
      expect(find.byTooltip('Pause animation'), findsNothing);
      expect(find.byTooltip('Replay'), findsNothing);
      await tap(t, 'Done');
      expect(find.text('Plug into HDMI IN'), findsOneWidget);
      expect(model.requests, 0);
    });
  }

  for (final pair in {
    'Nintendo': ['Nintendo Switch 2', 'Nintendo Switch'],
    'Xbox': ['Xbox Series X', 'Xbox Series S', 'Xbox One'],
    'PlayStation': ['PS5', 'PS4'],
  }.entries) {
    testWidgets('Newest ${pair.key} generations first, variants hidden', (
      t,
    ) async {
      await mount(t);
      await tap(t, pair.key);
      expect(find.text('Earlier PlayStations'), findsNothing);
      expect(find.text('PS3'), findsNothing);
      expect(find.text('Pro'), findsNothing);
      expect(find.text('One X'), findsNothing);
      expect(find.text('OLED'), findsNothing);
      final films = t
          .widgetList<ConsoleFilm>(find.byType(ConsoleFilm))
          .toList();
      expect(
        films.map((f) => f.slot),
        List.generate(pair.value.length, (i) => i),
      );
      var last = -1.0;
      for (final name in pair.value) {
        final text = find.text(name);
        final card = find.ancestor(
          of: text,
          matching: find.byType(FilledButton),
        );
        expect(
          find.descendant(of: card, matching: find.byType(ConsoleFilm)),
          findsOneWidget,
        );
        final x = t.getCenter(text).dx;
        expect(x, greaterThan(last));
        last = x;
      }
      await t.tap(find.byType(ConsoleFilm).first);
      await t.pumpAndSettle();
      if (pair.key == 'PlayStation') await tap(t, 'Pro');
      await tap(t, 'I have everything');
      await tap(t, 'Done');
      expect(find.byType(ConsoleFilm), findsOneWidget);
    });
  }
  for (final (family, generation, variant, name) in [
    ('PlayStation', 'PS5', 'Regular', 'PS5'),
    ('PlayStation', 'PS4', 'Slim', 'PS4 Slim'),
    ('Nintendo', 'Nintendo Switch', 'OLED', 'Nintendo Switch OLED'),
    ('Xbox', 'Xbox One', 'One X', 'Xbox One X'),
  ]) {
    testWidgets('Back from $name restores its model and generation choices', (
      t,
    ) async {
      await mount(t);
      for (final title in [family, generation, variant]) {
        await tap(t, title);
      }
      expect(find.textContaining('Your $name'), findsOneWidget);
      await t.tap(find.byTooltip('Back'));
      await t.pumpAndSettle();
      expect(find.text(variant), findsOneWidget);
      await t.tap(find.byTooltip('Back'));
      await t.pumpAndSettle();
      expect(find.text(generation), findsOneWidget);
      expect(find.text(variant), findsNothing);
    });
  }
  testWidgets(
    'Large text stacks the console cards and the image selects the right model',
    (t) async {
      await mount(t, reduced: true);
      await tap(t, 'Nintendo');
      final first = find.byKey(const ValueKey('console-card-switch2'));
      final second = find.byKey(const ValueKey('console-card-switch'));
      expect(t.getTopLeft(second).dy, greaterThan(t.getBottomLeft(first).dy));
      final image = find.descendant(
        of: second,
        matching: find.byType(ConsoleFilm),
      );
      expect(t.widget<ConsoleFilm>(image).still, isTrue);
      await t.ensureVisible(image);
      await t.tap(image);
      await t.pumpAndSettle();
      expect(find.text('OLED'), findsOneWidget);
      expect(find.text('Lite'), findsOneWidget);
      expect(find.byIcon(Icons.videogame_asset_outlined), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('Equipment uses detected accessories without a model selector', (
    t,
  ) async {
    await mount(t, reduced: true);
    model.engine.cards = [card('UGREEN 25773')];
    model.engine.changes.add(const EngineEvent('sourcesChanged'));
    await t.pumpAndSettle();
    for (final item in ['Nintendo', 'Nintendo Switch', 'OLED']) {
      await tap(t, item);
    }
    final art = t.widgetList<ConsoleFilm>(find.byType(ConsoleFilm));
    expect(art.map((e) => e.film), ['kitU', 'Nintendo']);
    expect(art.map((e) => e.slot), [0, 1]);
    expect(art.every((e) => e.still), isTrue);
    expect(find.textContaining('UGREEN'), findsNothing);
    await tap(t, 'I have everything');
    await tap(t, 'Done');
    expect(
      find.textContaining('middle socket marked HDMI OUT'),
      findsOneWidget,
    );
  });
  testWidgets('Switch 2 has one loop per choice and cable step', (t) async {
    await mount(t);
    for (final (label, film) in [
      ('', 'family'),
      ('Nintendo', 'Nintendo'),
      ('Nintendo Switch 2', 'kit'),
      ('I have everything', 'usb'),
      ('Done', 'switch2'),
      ('Done', 'input'),
      ('Done', 'output'),
      ('Done', 'access'),
    ]) {
      if (label.isNotEmpty) await tap(t, label);
      final tiles = t.widgetList<ConsoleFilm>(find.byType(ConsoleFilm));
      if (film == 'kit') {
        expect(tiles.map((t) => t.film), ['kit', 'Nintendo']);
        expect(find.textContaining('two HDMI cables'), findsOneWidget);
        expect(find.textContaining('only need one cable'), findsOneWidget);
        expect(find.textContaining('USB-C iPad'), findsNothing);
        final scene = t.getRect(find.byType(ConsoleFilm).first);
        final console = t.getRect(find.byType(ConsoleFilm).last);
        expect(console.right, lessThanOrEqualTo(scene.center.dx));
        expect(console.bottom, lessThanOrEqualTo(scene.center.dy));
        continue;
      }
      expect(
        tiles,
        hasLength(
          film == 'family'
              ? 3
              : film == 'Nintendo'
              ? 2
              : 1,
        ),
      );
      expect(tiles.every((clip) => clip.film == film), isTrue);
      if (film == 'switch2') {
        expect(find.textContaining('sideways'), findsOneWidget);
      }
      expect(find.byTooltip('Pause animation'), findsNothing);
    }
    expect(model.requests, 0);
  });
  testWidgets('Every guide film loops and has a reduced motion still', (
    t,
  ) async {
    await t.runAsync(() async {
      for (final film in {
        ...consoleFilms.values,
        ...setupFilms,
        ...pickerFilms,
      }) {
        for (final still in [false, true]) {
          final data = await rootBundle.load(
            'assets/guide/$film${still ? '-still' : ''}.webp',
          );
          final decoder = await ui.instantiateImageCodec(
            Uint8List.sublistView(data),
          );
          final spin = pickerFilms.contains(film);
          expect(
            decoder.frameCount,
            still
                ? 1
                : showsBothEnds(film)
                ? 160
                : spin
                ? 120
                : 80,
          );
          if (!still) expect(decoder.repetitionCount, -1);
          for (var i = 0; i < decoder.frameCount; i++) {
            final frame = await decoder.getNextFrame();
            if (!still) {
              expect(
                frame.duration.inMilliseconds,
                spin
                    ? 40
                    : showsBothEnds(film)
                    ? (i % 80 == 76 ? 425 : 25)
                    : holdsLastPose(film) && i == 76
                    ? 850
                    : 50,
              );
            }
            frame.image.dispose();
          }
          decoder.dispose();
        }
      }
    });
  });
}
