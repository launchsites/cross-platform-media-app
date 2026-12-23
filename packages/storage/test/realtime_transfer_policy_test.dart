import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late RealtimeTransferPolicy policy;
  setUp(() => policy = RealtimeTransferPolicy());
  TransferBudget sample(
    int second, {
    double? pressure = 0,
    int? pending,
    bool fresh = true,
    bool live = true,
    bool voice = false,
  }) => policy.update(
    now: Duration(seconds: second),
    recording: true,
    voice: voice,
    streaming: true,
    live: live,
    sample: fresh,
    congestion: pressure,
    queuedBytes: pending,
    outputBytesPerSecond: 750000,
  );
  test(
    'recording reserves room for calls, idle work can finish at full speed',
    () {
      TransferBudget check({
        bool record = false,
        bool voice = false,
        bool stalled = false,
      }) => policy.update(
        now: Duration.zero,
        recording: record,
        voice: voice,
        streaming: false,
        live: false,
        transferStalled: stalled,
      );
      expect(check(record: true).bytesPerSecond, 1250000);
      expect(check(record: true, voice: true).bytesPerSecond, 1000000);
      expect(check(voice: true, stalled: true).bytesPerSecond, 500000);
      expect(check().bytesPerSecond, isNull);
    },
  );
  test(
    'no positive budget until a measured connected sample, stale snapshots expire',
    () {
      expect(sample(0, live: false).congested, isTrue);
      expect(sample(1, pressure: null).bytesPerSecond, isNull);
      expect(sample(2).bytesPerSecond, 750000);
      expect(sample(10, fresh: false).bytesPerSecond, 750000);
      expect(sample(12, fresh: false).bytesPerSecond, isNull);
      expect(sample(13).bytesPerSecond, 750000);
      expect(sample(14, live: false).congested, isTrue);
    },
  );
  test(
    'rapid reports do not multiply cutbacks, deep backlog pauses immediately',
    () {
      expect(sample(0).bytesPerSecond, 750000);
      expect(sample(1, pending: 200000).bytesPerSecond, 375000);
      expect(sample(2, pressure: .6).bytesPerSecond, 375000);
      expect(sample(3, pressure: 1).bytesPerSecond, 187500);
      expect(sample(5, pressure: .2).bytesPerSecond, 125000);
      expect(sample(7, pressure: 1).congested, isTrue);
      for (int i = 8; i < 18; i++) {
        expect(sample(i).congested, isTrue);
      }
      expect(sample(18).bytesPerSecond, 125000);
      expect(sample(19, pending: 1200000).congested, isTrue);
    },
  );
  test(
    'healthy stream slowly increases, protects Discord and resets on stop',
    () {
      for (var i = 0; i <= 100; i++) {
        expect(
          sample(i, voice: true).bytesPerSecond,
          (6 + i ~/ 20).clamp(6, 8) * 125000,
        );
      }
      expect(
        sample(120).bytesPerSecond,
        750000,
        reason: 'stale sample restarts conservatively',
      );
      for (var i = 121; i <= 220; i++) {
        sample(i);
      }
      expect(sample(221).bytesPerSecond, 1250000);
      expect(sample(222, voice: true).bytesPerSecond, 1000000);
      expect(
        policy
            .update(
              now: Duration(seconds: 223),
              recording: false,
              voice: false,
              streaming: false,
              live: false,
            )
            .bytesPerSecond,
        isNull,
      );
    },
  );
}
