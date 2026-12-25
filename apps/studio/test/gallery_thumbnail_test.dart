import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/gallery_thumbnail.dart';

void main() {
  testWidgets('only visible covers advance, respecting reduced motion', (
    tester,
  ) async {
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    final frames = [base64Decode(png), base64Decode(png)];
    Widget tile() => SizedBox(
      height: 100,
      child: GalleryThumbnail(
        motionFrames: () => frames,
        fallback: const Text('Still'),
      ),
    );
    Widget gallery(bool reduce) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduce),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: SingleChildScrollView(
          child: Column(
            children: [tile(), const SizedBox(height: 900), tile()],
          ),
        ),
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(gallery(false));
    for (final frame in frames) {
      await tester.pump(const Duration(seconds: 1));
      expect(
        tester.widget<Image>(find.byType(Image)).image,
        MemoryImage(frame),
      );
    }
    await tester.pumpWidget(gallery(true));
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(Image), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'metadata paints first and a rebuild does not repeat the request',
    (tester) async {
      var calls = 0;
      final result = Completer<String?>();
      Widget tile(String id) => Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            Text(id),
            GalleryThumbnail(
              key: ValueKey(id),
              fallback: const Text('waiting'),
              load: () {
                expect(find.text(id), findsOneWidget);
                calls++;
                return result.future;
              },
            ),
          ],
        ),
      );
      await tester.pumpWidget(tile('Friday'));
      expect(find.text('waiting'), findsOneWidget);
      await tester.pumpWidget(tile('Friday'));
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox());
      result.complete('/stale.mp4');
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a remote preview survives a missing local copy', (tester) async {
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: GalleryThumbnail(
          fallback: const SizedBox(),
          preview: () => bytes,
          load: () async => throw const FileSystemException('gone'),
        ),
      ),
    );
    expect(find.byType(Image), findsNothing);
    await tester.pump();
    expect(tester.widget<Image>(find.byType(Image)).image, MemoryImage(bytes));
  });
}
