import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/preview_frames.dart';
import 'package:studio_app/gallery_date.dart';

void main() {
  test(
    'frames are ordered, bounded, keyed by part and close to the target',
    () {
      final cache = PreviewFrames(limit: 3);
      final a = Uint8List.fromList([1]);
      final b = Uint8List.fromList([2]);
      cache.remember('a', const Duration(seconds: 5), b);
      cache.remember('a', Duration.zero, a);
      cache.remember('b', Duration.zero, b);
      expect(cache.lookup('a', const Duration(seconds: 5)), b);
      expect(cache.lookup('a', const Duration(seconds: 1)), a);
      expect(cache.lookup('a', const Duration(seconds: 3)), isNull);
      expect(cache.lookup('b', Duration.zero), b);
      cache.remember('c', Duration.zero, a);
      expect(cache.lookup('a', const Duration(seconds: 5)), isNull);
    },
  );
  test('Gallery uses British ordinal dates', () {
    expect(galleryDate(DateTime(2026, 12, 22)), 'Tuesday, 22nd December 2026');
    for (final day in [
      '1st',
      '2nd',
      '3rd',
      '11th',
      '12th',
      '13th',
      '21st',
      '23rd',
      '31st',
    ]) {
      expect(
        galleryDate(
          DateTime(2026, 12, int.parse(day.substring(0, day.length - 2))),
          compact: true,
        ),
        '$day Dec 2026',
      );
    }
  });
}
