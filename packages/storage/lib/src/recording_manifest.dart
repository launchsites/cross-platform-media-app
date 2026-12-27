import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'provider.dart';
import 'transfer_database.dart';
import 'transfer_queue.dart';

final class ExpectedRemoteSegment {
  ExpectedRemoteSegment({
    required this.id,
    required this.recordingId,
    required this.sequence,
    required this.startOffsetUs,
    required this.endOffsetUs,
    required this.sizeBytes,
    required this.sha256,
  }) {
    manifestId(id);
    manifestId(recordingId);
    if (sequence < 0 ||
        startOffsetUs < 0 ||
        endOffsetUs <= startOffsetUs ||
        sizeBytes <= 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sha256)) {
      throw const FormatException('Invalid expected segment');
    }
  }
  final String id, recordingId, sha256;
  final int sequence, startOffsetUs, endOffsetUs, sizeBytes;
  factory ExpectedRemoteSegment.fromJson(Map<String, Object?> json) =>
      ExpectedRemoteSegment(
        id: manifestId(json['id']),
        recordingId: manifestId(json['recordingId']),
        sequence: manifestInt(json['sequence']),
        startOffsetUs: manifestInt(json['startOffsetUs']),
        endOffsetUs: manifestInt(json['endOffsetUs']),
        sizeBytes: manifestInt(json['sizeBytes']),
        sha256: json['sha256'] is String
            ? json['sha256'] as String
            : throw const FormatException(),
      );
  Map<String, Object?> toJson() => {
    'id': id,
    'recordingId': recordingId,
    'sequence': sequence,
    'startOffsetUs': startOffsetUs,
    'endOffsetUs': endOffsetUs,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
  };
}

/// Authoritative capture completion is separate from remote availability. A
/// manifest may arrive before some parts; the index verifies every expected part.
final class RecordingFinalManifest {
  RecordingFinalManifest({
    required Map<String, Object?> recording,
    required List<ExpectedRemoteSegment> expectedSegments,
    required this.captureComplete,
    required this.finalEndOffsetUs,
  }) : recording = Map.unmodifiable(
         Map<String, Object?>.from(jsonDecode(jsonEncode(recording)) as Map),
       ),
       expectedSegments = List.unmodifiable(
         [...expectedSegments]
           ..sort((a, b) => a.sequence.compareTo(b.sequence)),
       ) {
    manifestId(recording['id']);
    manifestLabel(recording['creatorName']);
    manifestLabel(recording['sourceName']);
    if (recording['title'] != null) manifestLabel(recording['title']);
    manifestTime(recording['startUtc']);
    final width = manifestInt(recording['width']),
        height = manifestInt(recording['height']);
    final rate = recording['fps'];
    if (width < 1 ||
        width > 16384 ||
        height < 1 ||
        height > 16384 ||
        rate is! num ||
        !rate.toDouble().isFinite ||
        rate <= 0 ||
        rate > 1000 ||
        finalEndOffsetUs < 0 ||
        expectedSegments.length > 100000)
      throw const FormatException('Invalid final manifest');
    for (final field in ['creatorId', 'deviceId']) {
      if (recording[field] != null) manifestIdentity(recording[field]);
    }
    if (recording['endUtc'] != null &&
        manifestTime(recording['endUtc']).isBefore(startUtc)) {
      throw const FormatException('Invalid recording end');
    }
    final sequences = <int>{};
    for (final segment in this.expectedSegments) {
      if (segment.recordingId != id || !sequences.add(segment.sequence)) {
        throw const FormatException('Conflicting expected segments');
      }
    }
    if (this.expectedSegments.isEmpty) {
      if (captureComplete || finalEndOffsetUs != 0)
        throw const FormatException(
          'A complete recording must contain footage',
        );
    } else {
      if (finalEndOffsetUs != this.expectedSegments.last.endOffsetUs) {
        throw const FormatException(
          'Final offset does not match expected footage',
        );
      }
      if (captureComplete && !contiguous)
        throw const FormatException('A complete recording has missing parts');
    }
    manifestOffsetEnd(startUtc, finalEndOffsetUs);
  }
  final Map<String, Object?> recording;
  final List<ExpectedRemoteSegment> expectedSegments;
  final bool captureComplete;
  final int finalEndOffsetUs;
  String get id => recording['id'] as String;
  String get creatorName => recording['creatorName'] as String;
  String get sourceName => recording['sourceName'] as String;
  String? get title => recording['title'] as String?;
  String? get creatorId => recording['creatorId'] as String?;
  String? get deviceId => recording['deviceId'] as String?;
  DateTime get startUtc => manifestTime(recording['startUtc']);
  int get width => recording['width'] as int;
  int get height => recording['height'] as int;
  double get fps => (recording['fps'] as num).toDouble();
  bool get contiguous {
    if (expectedSegments.isEmpty) return false;
    if (expectedSegments.first.startOffsetUs != 0 ||
        (expectedSegments.first.sequence != 0 &&
            expectedSegments.first.sequence != 1))
      return false;
    for (var i = 1; i < expectedSegments.length; i++) {
      if (expectedSegments[i].sequence !=
              expectedSegments[i - 1].sequence + 1 ||
          expectedSegments[i].startOffsetUs !=
              expectedSegments[i - 1].endOffsetUs)
        return false;
    }
    return true;
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'kind': 'recordingManifest',
    'recording': recording,
    'captureComplete': captureComplete,
    'expectedSegmentCount': expectedSegments.length,
    'finalEndOffsetUs': finalEndOffsetUs,
    'expectedSegments': expectedSegments
        .map((s) => s.toJson())
        .toList(growable: false),
  };
  factory RecordingFinalManifest.fromJson(Map<String, Object?> json) {
    if (json['schemaVersion'] != 1 ||
        json['kind'] != 'recordingManifest' ||
        json['recording'] is! Map ||
        json['expectedSegments'] is! List ||
        json['captureComplete'] is! bool)
      throw const FormatException('Unsupported final manifest');
    final parts = json['expectedSegments'] as List;
    if (parts.length != manifestInt(json['expectedSegmentCount']) ||
        parts.length > 100000) {
      throw const FormatException('Invalid expected segment count');
    }
    return RecordingFinalManifest(
      recording: Map<String, Object?>.from(json['recording'] as Map),
      expectedSegments: parts
          .map(
            (s) => ExpectedRemoteSegment.fromJson(
              s is Map
                  ? Map<String, Object?>.from(s)
                  : throw const FormatException(),
            ),
          )
          .toList(),
      captureComplete: json['captureComplete'] as bool,
      finalEndOffsetUs: manifestInt(json['finalEndOffsetUs']),
    );
  }

  // The queue stores the exact JSON written by enqueueUpload. A new
  // sandbox root is safe only if the generated file still matches that copy.
  static RecordingFinalManifest? verifiedCopy({
    required String path,
    required String key,
    required Map<String, Object?> metadata,
    required String digest,
    required int bytes,
  }) {
    if (metadata['kind'] != 'recordingManifest' ||
        bytes > 256 * 1024 ||
        p.basename(path) != 'Shared Recording Manifest.json')
      return null;
    try {
      final manifest = RecordingFinalManifest.fromJson(metadata);
      if (!manifest.captureComplete ||
          !manifest.contiguous ||
          p.basename(p.dirname(path)) != manifest.id ||
          key != '${manifest.id}/Recording Manifest.json')
        return null;
      final expected = utf8.encode(jsonEncode(manifest.toJson()));
      return expected.length == bytes &&
              sha256.convert(expected).toString() == digest
          ? manifest
          : null;
    } on FormatException {
      return null;
    }
  }

  /// Writes only generated metadata, then queues an ordinary JSON manifest.
  /// Call once native capture has supplied its definitive final segment count.
  Future<TransferJob> enqueueUpload({
    required TransferQueue queue,
    required String providerId,
    required File localFile,
    String? transferId,
  }) async {
    if (!p.isAbsolute(localFile.path) ||
        p.extension(localFile.path).toLowerCase() != '.json') {
      throw const ProviderFailure(
        'Choose an app-owned JSON destination for the recording manifest.',
      );
    }
    if (await FileSystemEntity.type(localFile.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ProviderFailure(
        'The manifest destination contains a symbolic link.',
      );
    }
    if (await localFile.exists()) {
      try {
        if (await localFile.length() > 256 * 1024)
          throw const FormatException();
        final previous = RecordingFinalManifest.fromJson(
          Map<String, Object?>.from(
            jsonDecode(await localFile.readAsString()) as Map,
          ),
        );
        if (previous.id != id) throw const FormatException();
      } catch (_) {
        throw const ProviderFailure(
          'Another local file already uses the manifest filename.',
        );
      }
    }
    await localFile.parent.create(recursive: true);
    final pending = File(
      p.join(
        localFile.parent.path,
        '.${p.basename(localFile.path)}.${newTransferId()}.tmp',
      ),
    );
    final encoded = jsonEncode(toJson());
    if (utf8.encode(encoded).length > 256 * 1024) {
      throw const ProviderFailure(
        'The recording manifest is too large to share in one index entry.',
      );
    }
    await pending.writeAsString(encoded, flush: true);
    await pending.rename(localFile.path);
    return queue.enqueueUpload(
      providerId: providerId,
      sourcePath: localFile.path,
      remoteKey: '$id/Recording Manifest.json',
      id: transferId ?? 'manifest-$id',
      metadata: toJson(),
    );
  }
}

String manifestId(Object? value) =>
    value is String &&
        RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$').hasMatch(value)
    ? value
    : throw const FormatException('Invalid recording identifier');
String manifestLabel(Object? value) =>
    value is String &&
        value.trim().isNotEmpty &&
        value.length <= 512 &&
        !value.codeUnits.any((c) => c < 32 || c == 127)
    ? value
    : throw const FormatException('Invalid recording label');
int manifestInt(Object? value) =>
    value is int ? value : throw const FormatException('Expected integer');
DateTime manifestTime(Object? value) {
  if (value is! String || !RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(value))
    throw const FormatException('Timestamp needs a timezone');
  return DateTime.tryParse(value)?.toUtc() ??
      (throw const FormatException('Invalid timestamp'));
}

DateTime manifestOffsetEnd(DateTime start, int offsetUs) {
  if (offsetUs < 0) throw const FormatException('Invalid capture offset');
  try {
    final end = start.add(Duration(microseconds: offsetUs));
    if (end.difference(start).inMicroseconds != offsetUs)
      throw const FormatException('Invalid capture offset');
    return end;
  } on ArgumentError {
    throw const FormatException('Capture offset outside supported date range');
  }
}

String manifestIdentity(Object? value) =>
    value is String &&
        RegExp(
          r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$',
        ).hasMatch(value)
    ? value
    : throw const FormatException('Invalid stable participant or device UUID');
