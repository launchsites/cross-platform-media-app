import 'dart:math' as math;

const studioGigabyte = 1000000000;

/// A soft target applies to local recording media. Original captures and
/// unverified downloads can exceed it, and never become eviction candidates.
final class StudioStoragePolicy {
  final int days, gigabytes;
  const StudioStoragePolicy({this.days = 0, this.gigabytes = 0});
  static bool telegramReady(Map<String, Object?> state) {
    final updates = state['updates'];
    if (state['@type'] != 'updates' || updates is! List) return false;
    final last = updates
        .whereType<Map>()
        .where((u) => u['@type'] == 'updateConnectionState')
        .lastOrNull?['state'];
    return last is Map && last['@type'] == 'connectionStateReady';
  }

  static const ageOptions = [0, 1, 5, 14, 30, 90];
  static const sizeOptions = [0, 5, 10, 20, 30, 50, 100, 200, 500];
  factory StudioStoragePolicy.read(Object? data) {
    if (data is! Map) return const StudioStoragePolicy();
    final days = data['days'];
    final size = data['gb'];
    return StudioStoragePolicy(
      days: days is int && ageOptions.contains(days) ? days : 0,
      gigabytes: size is int && sizeOptions.contains(size) ? size : 0,
    );
  }
  Map<String, int> toJson() => {'days': days, 'gb': gigabytes};
  bool get automatic => days > 0 || gigabytes > 0;
  bool aboveTarget(int used) =>
      gigabytes > 0 && used > gigabytes * studioGigabyte;

  List<String> select({
    required Iterable<StudioCacheItem> replaceable,
    required DateTime now,
    required int totalBytes,
    bool clearAll = false,
  }) {
    final items = replaceable.toList()
      ..sort((a, b) => a.savedAt.compareTo(b.savedAt));
    final remove = <String>[];
    for (final item in items) {
      if (clearAll ||
          aboveTarget(totalBytes) ||
          days > 0 && now.difference(item.savedAt) >= Duration(days: days)) {
        remove.add(item.id);
        totalBytes -= item.bytes;
      }
    }
    return remove;
  }

  /// Allows headroom for the recording, local finalisation and audio. The
  /// native engine remains responsible for protecting against sudden disk loss.
  static int nextPartBytes(int seconds, {num? videoBitsPerSecond}) {
    final rate =
        videoBitsPerSecond != null &&
            videoBitsPerSecond.isFinite &&
            videoBitsPerSecond > 0
        ? videoBitsPerSecond
        : 12000000;
    return math.min(1800000000, ((rate + 256000) * seconds / 8 * 1.1).ceil());
  }

  static int neededFreeBytes(
    int partBytes, {
    required bool ios,
    bool sameDriveShare = false,
  }) => (ios ? 3000000000 : 536870912) + partBytes * (sameDriveShare ? 3 : 2);
}

final class StudioCacheItem {
  const StudioCacheItem(this.id, this.bytes, this.savedAt);
  final String id;
  final int bytes;
  final DateTime savedAt;
}

/// The cache budget includes existing local recordings. Leave space for a
/// recording and a temporary copy during download verification.
int recentDownloadBudget({
  required int used,
  required int target,
  required int free,
  required int reserve,
}) {
  return math.max(0, math.min(target - used, (free - reserve) ~/ 2));
}

List<T> newestWholeRecordings<T>(
  Iterable<T> newestFirst,
  int budget,
  int Function(T) size,
) {
  final selected = <T>[];
  for (final item in newestFirst) {
    final bytes = size(item);
    if (bytes <= 0) continue;
    if (bytes > budget) break;
    selected.add(item);
    budget -= bytes;
  }
  return selected;
}
