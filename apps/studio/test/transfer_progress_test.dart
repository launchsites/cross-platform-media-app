import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/transfer_progress.dart';
import 'package:studio_storage/studio_storage.dart';

TransferJob _job({
  required TransferStatus status,
  required TransferDirection direction,
  int transferred = 3902000000,
  int? total = 5000000000,
  DateTime? nextAttemptUtc,
}) => TransferJob(
  id: 'synthetic-transfer',
  providerId: 'synthetic-workspace',
  direction: direction,
  localPath: 'synthetic-original',
  remoteKey: 'synthetic-shared-file',
  status: status,
  transferredBytes: transferred,
  totalBytes: total,
  bytesPerSecond: 6100000,
  attempts: 1,
  createdUtc: DateTime.utc(2026),
  updatedUtc: DateTime.utc(2026),
  nextAttemptUtc: nextAttemptUtc,
  metadata: const {},
);

void main() {
  for (final direction in TransferDirection.values) {
    testWidgets(
      'percent, fresh estimate and stall update for ${direction.name}',
      (tester) async {
        final moving = direction == TransferDirection.upload
            ? TransferStatus.uploading
            : TransferStatus.downloading;
        Duration? age = const Duration(seconds: 1);
        Future<void> show(TransferJob job) => tester.pumpWidget(
          MaterialApp(
            home: TransferProgressDetails(job: job, progressAge: () => age),
          ),
        );

        await show(_job(status: moving, direction: direction));
        expect(find.text('78.04%'), findsOneWidget);
        expect(find.text('About 3 min left to transfer'), findsOneWidget);
        expect(
          find.text(
            direction == TransferDirection.upload
                ? 'Still uploading'
                : 'Still downloading',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('GB'), findsNothing);
        expect(find.textContaining('/s'), findsNothing);

        await show(
          _job(status: moving, direction: direction, transferred: 3904000000),
        );
        expect(find.text('78.08%'), findsOneWidget);
        age = const Duration(seconds: 7);
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('78.08%'), findsOneWidget);
        expect(find.text('No progress for 7 seconds'), findsOneWidget);
        expect(find.textContaining('left to transfer'), findsNothing);

        age = Duration.zero;
        await show(_job(status: TransferStatus.paused, direction: direction));
        expect(find.text('78.04%'), findsOneWidget);
        expect(find.textContaining('left to transfer'), findsNothing);
        expect(find.textContaining('Still '), findsNothing);

        await show(
          _job(
            status: TransferStatus.waitingForNetwork,
            direction: direction,
            nextAttemptUtc: DateTime.utc(2026, 12, 17),
          ),
        );
        expect(
          find.text('Studio will try again automatically'),
          findsOneWidget,
        );
        expect(find.textContaining('left to transfer'), findsNothing);

        await show(
          _job(
            status: TransferStatus.verifying,
            direction: direction,
            transferred: 5000000000,
          ),
        );
        expect(find.textContaining('%'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(
          find.text(
            direction == TransferDirection.upload
                ? 'Confirming the upload'
                : 'Checking the downloaded file',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('left to transfer'), findsNothing);

        await show(
          _job(
            status: TransferStatus.completed,
            direction: direction,
            transferred: 5000000000,
          ),
        );
        expect(find.text('100.0%'), findsOneWidget);
        expect(find.text('Confirming the upload'), findsNothing);
        expect(find.text('Checking the downloaded file'), findsNothing);
      },
    );
  }

  testWidgets('unknown and almost finished transfers show honest progress', (
    tester,
  ) async {
    Future<void> show({int? total, required int transferred}) =>
        tester.pumpWidget(
          MaterialApp(
            home: TransferProgressDetails(
              job: _job(
                status: TransferStatus.uploading,
                direction: TransferDirection.upload,
                transferred: transferred,
                total: total,
              ),
              progressAge: () => null,
            ),
          ),
        );
    await show(transferred: 0);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('Waiting for progress'), findsOneWidget);
    expect(find.textContaining('%'), findsNothing);
    await show(total: 5000000000, transferred: 4999999999);
    expect(find.text('99.99%'), findsOneWidget);
    expect(find.text('100.0%'), findsNothing);
    expect(find.textContaining('left to transfer'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'full unconfirmed, failed and cancelled transfers never show 100%',
    (tester) async {
      for (final status in [
        TransferStatus.uploading,
        TransferStatus.paused,
        TransferStatus.waitingForNetwork,
        TransferStatus.failed,
        TransferStatus.cancelled,
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: TransferProgressDetails(
              job: _job(
                status: status,
                direction: TransferDirection.upload,
                transferred: 5000000000,
              ),
              progressAge: () => Duration.zero,
            ),
          ),
        );
        expect(find.text('100.0%'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        if (status == TransferStatus.uploading) {
          expect(find.text('Confirming the upload'), findsOneWidget);
        }
      }
    },
  );
}
