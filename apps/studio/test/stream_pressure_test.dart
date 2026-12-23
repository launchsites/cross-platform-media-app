import 'package:flutter_test/flutter_test.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

void main() {
  test(
    'real Apple reports do not inherit pressure from previous snapshots',
    () async {
      final session = AppleBroadcastSession(
        Stream.fromIterable([
          {
            'type': 'streamState',
            'active': true,
            'phase': 'live',
            'congestion': 1,
            'queuedBytes': 480000,
          },
          {
            'type': 'streamState',
            'active': true,
            'phase': 'live',
            'congestion': 0,
          },
          {'type': 'streamState', 'active': false, 'phase': 'stopped'},
        ]),
      );
      final events = await session.changes.toList();
      expect(events.first.queuedBytes, 480000);
      expect(events[1].queuedBytes, isNull);
      expect(events[1].congestion, 0);
      expect(events.last.active, isFalse);
      expect(events.last.congestion, isNull);
    },
  );
}
