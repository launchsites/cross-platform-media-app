import 'package:studio_storage/studio_storage.dart';

const downloadingEditingFootage = 'Downloading footage';
const checkingDownloadedFootage = 'Checking downloaded footage';
const savingEditingFiles = 'Saving editing files';

typedef EditingProgress = ({String status, double? fraction});

/// Sum the last measured progress across all requested parts. The queue keeps
/// each measurement through a stall or pause and replaces it on a new sample.
EditingProgress editingDownloadProgress(
  Set<String> requested,
  Iterable<TransferJob> jobs,
) {
  final selected = jobs.where((job) => requested.contains(job.id)).toList();
  if (requested.isEmpty || selected.length != requested.length) {
    return (status: downloadingEditingFootage, fraction: null);
  }
  if (selected.every(
    (job) =>
        job.status == TransferStatus.completed ||
        job.status == TransferStatus.verifying,
  )) {
    return (status: checkingDownloadedFootage, fraction: null);
  }
  final statuses = selected.map((job) => job.status).toSet();
  final (label, detail) = switch (statuses) {
    _ when statuses.contains(TransferStatus.waitingForNetwork) => (
      'Waiting for a connection to download footage',
      null,
    ),
    _ when statuses.contains(TransferStatus.paused) => (
      'Footage download paused',
      'Resume it in Transfers.',
    ),
    _ when statuses.contains(TransferStatus.waitingForProvider) => (
      'Waiting for the sharing service',
      null,
    ),
    _ => (downloadingEditingFootage, null),
  };
  final suffix = detail == null ? '' : '. $detail';
  var received = 0;
  var expected = 0;
  for (final job in selected) {
    final metadata = job.metadata['expectedRemoteFile'];
    final bytes = metadata is Map ? metadata['bytes'] : null;
    if (bytes is! int || bytes <= 0) {
      return (status: '$label$suffix', fraction: null);
    }
    expected += bytes;
    if (job.transferredBytes != 0) {
      if (job.totalBytes != bytes ||
          job.transferredBytes < 0 ||
          job.transferredBytes > bytes) {
        return (status: '$label$suffix', fraction: null);
      }
      received += job.transferredBytes;
    }
  }
  final fraction = received / expected;
  final percent = editingPhasePercent(fraction);
  if (percent == null) return (status: '$label$suffix', fraction: null);
  final progress = label == downloadingEditingFootage
      ? percent
      : '$percent downloaded';
  return (status: '$label · $progress$suffix', fraction: fraction);
}

/// Never rounds an in-flight phase up to 100%. Completion is shown only after
/// the full editing request has saved and its output has been recorded.
String? editingPhasePercent(num? fraction) {
  if (fraction == null ||
      !fraction.isFinite ||
      fraction <= 0 ||
      fraction >= 1) {
    return null;
  }
  final hundredths = (fraction * 10000).floor();
  if (hundredths == 0) return null;
  final fixed = (hundredths / 100).toStringAsFixed(2);
  return '${fixed.replaceFirst(RegExp(r'\.?0+$'), '')}%';
}

String editingProcessingStatus(
  String phase, {
  int? recordingIndex,
  int? totalRecordings,
  String? joinPercent,
}) {
  final label = switch (phase) {
    'Validating recordings' => 'Checking source footage',
    'Joining gameplay' || 'Joining recording' => 'Joining footage',
    'Aligning gameplay' || 'Correcting gameplay clock' => 'Aligning footage',
    'Checking original recordings' ||
    'Publishing export' => 'Checking original footage',
    'Verifying files' => 'Checking editing files',
    'Recovered completed export' || 'Completed' => savingEditingFiles,
    'Extracting audio' || 'Saving aligned audio' => 'Preparing audio tracks',
    _ when phase.startsWith('Checking part ') => 'Checking source footage',
    _
        when phase.startsWith('Preparing ') ||
            phase.startsWith('Correcting ') ||
            phase.startsWith('Encoding corrected audio ') =>
      'Preparing audio tracks',
    _ => 'Preparing editing files',
  };
  return [
    label,
    if (recordingIndex != null &&
        totalRecordings != null &&
        totalRecordings > 1)
      'recording ${recordingIndex + 1} of $totalRecordings',
    ?joinPercent,
  ].join(' · ');
}
