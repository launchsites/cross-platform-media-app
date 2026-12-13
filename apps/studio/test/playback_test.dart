import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/playback.dart';

void main() {
  test('logical seek crosses segment boundaries with one common origin', () {
    final t = PlaybackTimeline([
      const PlaybackPart('one', Duration(seconds: 5)),
      const PlaybackPart('two', Duration(seconds: 7)),
    ]);
    expect(t.duration, const Duration(seconds: 12));
    expect(t.locate(const Duration(seconds: 4)), (
      0,
      const Duration(seconds: 4),
    ));
    expect(t.locate(const Duration(seconds: 5)), (1, Duration.zero));
    expect(t.locate(const Duration(seconds: 8)), (
      1,
      const Duration(seconds: 3),
    ));
    expect(t.locate(const Duration(seconds: -1)), (0, Duration.zero));
    expect(t.locate(const Duration(hours: 1)), (1, const Duration(seconds: 7)));
  });
  test('empty and zero-duration recordings cannot masquerade as playable', () {
    expect(() => PlaybackTimeline([]), throwsArgumentError);
    expect(
      () => PlaybackTimeline([const PlaybackPart('zero', Duration.zero)]),
      throwsArgumentError,
    );
  });
}
