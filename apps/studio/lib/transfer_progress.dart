import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:studio_storage/studio_storage.dart';

String _estimate(Duration duration) {
  if (duration < const Duration(minutes: 1)) {
    return 'Less than a minute left to transfer';
  }
  final minutes = (duration.inSeconds / 60).round();
  if (minutes < 60) return 'About $minutes min left to transfer';
  final hours = minutes ~/ 60;
  final remainder = minutes % 60;
  return 'About $hours hr${remainder == 0 ? '' : ' $remainder min'} left to transfer';
}

String _seconds(int seconds) => '$seconds second${seconds == 1 ? '' : 's'}';

class TransferProgressDetails extends StatefulWidget {
  const TransferProgressDetails({
    super.key,
    required this.job,
    this.compact = false,
    required this.progressAge,
  });

  final TransferJob job;
  final bool compact;
  final Duration? Function() progressAge;

  @override
  State<TransferProgressDetails> createState() =>
      _TransferProgressDetailsState();
}

class _TransferProgressDetailsState extends State<TransferProgressDetails> {
  Timer? _ticker;

  bool get _moving =>
      widget.job.status == TransferStatus.uploading ||
      widget.job.status == TransferStatus.downloading;

  @override
  void initState() {
    super.initState();
    _updateTicker();
  }

  @override
  void didUpdateWidget(TransferProgressDetails oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateTicker();
  }

  void _updateTicker() {
    if (_moving || (widget.compact && widget.job.nextAttemptUtc != null)) {
      _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) {
        setState(() {});
      });
    } else {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final job = widget.job;
    final total = job.totalBytes;
    final completed = job.status == TransferStatus.completed;
    final allBytes =
        total != null && total > 0 && job.transferredBytes >= total;
    final checking =
        job.status == TransferStatus.verifying || (_moving && allBytes);
    final fraction = completed
        ? 1.0
        : total == null || total <= 0 || allBytes || checking
        ? null
        : (job.transferredBytes / total).clamp(0.0, 1.0);
    String? percent;
    if (fraction != null) {
      // Two decimals show movement on large files without rounding up to done.
      final value = completed
          ? '100.00'
          : (math.min(9999, (fraction * 10000).round()) / 100).toStringAsFixed(
              2,
            );
      percent =
          '${value.endsWith('0') ? value.substring(0, value.length - 1) : value}%';
    }
    final age = _moving ? widget.progressAge() : null;
    final recent = age != null && age < TransferQueue.progressFreshness;
    final estimate = !checking && recent && job.bytesPerSecond >= 1
        ? job.estimatedRemaining
        : null;
    final uploading = job.direction == TransferDirection.upload;
    final activity = switch (job.status) {
      _ when checking =>
        uploading ? 'Confirming the upload' : 'Checking the downloaded file',
      TransferStatus.uploading || TransferStatus.downloading =>
        age == null
            ? 'Waiting for progress'
            : recent
            ? uploading
                  ? 'Still uploading'
                  : 'Still downloading'
            : 'No progress for ${_seconds(age.inSeconds)}',
      TransferStatus.waitingForNetwork || TransferStatus.waitingForProvider
          when job.nextAttemptUtc != null =>
        'Studio will try again automatically',
      _ => null,
    };
    if (widget.compact) {
      final retry = job.nextAttemptUtc;
      if (retry != null && !_moving && !checking) {
        final seconds = retry.difference(DateTime.now().toUtc()).inSeconds;
        return Text(
          seconds > 0 ? 'Retrying in ${_seconds(seconds)}' : 'Ready to retry',
        );
      }
      final starting = job.transferredBytes == 0;
      final detail = checking
          ? activity
          : starting
          ? (uploading ? 'Preparing upload…' : 'Connecting…')
          : estimate != null
          ? _estimate(estimate)
          : activity;
      return Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              [if (!starting && percent != null) percent, ?detail].join(' · '),
            ),
            const SizedBox(height: 5),
            LinearProgressIndicator(value: starting ? null : fraction),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (percent != null) ...[
          Text(percent, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: fraction, semanticsValue: percent),
          const SizedBox(height: 8),
        ],
        if (estimate != null) Text(_estimate(estimate)),
        if (activity != null) Text(activity),
      ],
    );
  }
}
