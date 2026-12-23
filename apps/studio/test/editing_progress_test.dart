import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/editing_progress.dart';
import 'package:studio_storage/studio_storage.dart';

void main() {
  test('editing download progress is weighted across requested parts', () {
    final part1 = _part('first', 600, received: 600);
    final part2 = _part('second', 2400, status: TransferStatus.waiting);
    final unrelated = _part('unrelated', 7500, received: 7500);
    expect(
      _status({'first', 'second'}, [part1, part2, unrelated]),
      'Downloading footage · 20%',
    );
    expect(
      _status(
        {'first', 'second'},
        [part1, _part('second', 2400, received: 1682, speed: 100)],
      ),
      'Downloading footage · 76.06%',
    );
  });

  test('editing retains last measurements through stalls and pauses', () {
    final first = _part('first', 600, received: 600);
    expect(
      _status(
        {'first', 'second'},
        [first, _part('second', 2400, received: 1500)],
      ),
      'Downloading footage · 70%',
    );
    expect(
      _status(
        {'first', 'second'},
        [
          first,
          _part('second', 2400, received: 1500, status: TransferStatus.paused),
        ],
      ),
      'Footage download paused · 70% downloaded. Resume it in Transfers.',
    );
  });

  test('unknown or inconsistent totals suppress a download percentage', () {
    final first = _part('first', 600, received: 600);
    expect(_status({'first', 'second'}, [first]), downloadingEditingFootage);
    expect(
      _status({'first', 'second'}, [first, _part('second', null)]),
      downloadingEditingFootage,
    );
    expect(
      _status(
        {'first', 'second'},
        [
          first,
          _part('second', 2400, received: 100, speed: 50, reportedTotal: 1200),
        ],
      ),
      downloadingEditingFootage,
    );
  });

  test('completed bytes move to verification without displaying 100%', () {
    expect(editingPhasePercent(.9999999), '99.99%');
    expect(editingPhasePercent(1), isNull);
    expect(editingPhasePercent(0), isNull);
    expect(editingPhasePercent(double.nan), isNull);
    expect(
      _status(
        {'first', 'second'},
        [
          _part('first', 600, received: 600),
          _part(
            'second',
            2400,
            status: TransferStatus.verifying,
            received: 2400,
          ),
        ],
      ),
      checkingDownloadedFootage,
    );
    expect(
      editingProcessingStatus('Completed'),
      savingEditingFiles,
      reason: 'The exporter still needs to finish the editing request.',
    );
  });

  test('the native progress percentage stays scoped to a join', () {
    expect(
      editingProcessingStatus(
        'Joining recording',
        recordingIndex: 1,
        totalRecordings: 3,
        joinPercent: editingPhasePercent(.7849),
      ),
      'Joining footage · recording 2 of 3 · 78.49%',
    );
    expect(
      editingProcessingStatus('Verifying files'),
      'Checking editing files',
    );
  });
}

TransferJob _part(
  String id,
  int? expected, {
  TransferStatus? status,
  int received = 0,
  int? reportedTotal,
  double speed = 0,
}) => TransferJob(
  id: id,
  providerId: 'workspace',
  direction: TransferDirection.download,
  localPath: '/fixture/$id',
  remoteKey: id,
  status:
      status ??
      (received == expected
          ? TransferStatus.completed
          : TransferStatus.downloading),
  transferredBytes: received,
  totalBytes: reportedTotal ?? expected,
  bytesPerSecond: speed,
  attempts: 1,
  createdUtc: DateTime.utc(2026),
  updatedUtc: DateTime.utc(2026),
  nextAttemptUtc: null,
  metadata: {
    if (expected != null) 'expectedRemoteFile': {'bytes': expected},
  },
);

String _status(Set<String> requested, List<TransferJob> jobs) =>
    editingDownloadProgress(requested, jobs).status;
