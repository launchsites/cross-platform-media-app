import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/gallery_thumbnail_queue.dart';

void main() {
  test(
    'deduplicates requests, bounds backlog and drains safely on close',
    () async {
      final queue = GalleryThumbnailQueue();
      final started = Completer<void>();
      final release = Completer<String?>();
      final first = queue.run('visible', () {
        started.complete();
        return release.future;
      });
      await started.future;
      expect(
        queue.run('visible', () async => throw StateError('Duplicate decoder')),
        same(first),
      );
      var extraDecodes = 0;
      final backlog = [
        for (var i = 1; i < GalleryThumbnailQueue.maximumPending; i++)
          queue.run('visible-$i', () async {
            extraDecodes++;
            return 'image';
          }),
      ];
      expect(
        await queue.run(
          'beyond-capacity',
          () async => throw StateError('Overflow'),
        ),
        isNull,
      );
      expect(extraDecodes, 0);
      final closing = queue.close();
      release.complete('cache-image');
      expect(await first, 'cache-image');
      await closing;
      expect(await Future.wait(backlog), everyElement(isNull));
      expect(extraDecodes, 0);
    },
  );

  test(
    'keeps the placeholder on decode failure without restarting immediately',
    () async {
      final queue = GalleryThumbnailQueue();
      final failure = await queue.run('changed-media', () async {
        throw StateError('The fixture simulates an unreadable clip.');
      });
      expect(failure, isNull);
      expect(
        await queue.run('changed-media', () async => 'unexpected'),
        isNull,
      );
      expect(
        await queue.run('replacement-media', () async => 'replacement'),
        'replacement',
      );
      await queue.close();
    },
  );
}
