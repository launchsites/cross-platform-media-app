import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'obs_client.dart';
import 'native_policy.dart';

abstract interface class ClosedFileProbe {
  Future<bool> isClosed(String path);
}

/// An exclusive Win32 read-open conflicts with an existing muxer write handle.
/// This gate is stronger than a stable size or a successful ffprobe invocation.
/// A successful probe does not establish media validity; validate/remux next.
class WindowsClosedFileProbe implements ClosedFileProbe {
  @override
  Future<bool> isClosed(String path) async {
    if (!Platform.isWindows) {
      throw UnsupportedError('OBS file-close verification requires Windows.');
    }
    final kernel = DynamicLibrary.open('kernel32.dll');
    final create = kernel
        .lookupFunction<
          IntPtr Function(
            Pointer<Utf16>,
            Uint32,
            Uint32,
            Pointer<Void>,
            Uint32,
            Uint32,
            IntPtr,
          ),
          int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
        >('CreateFileW');
    final close = kernel
        .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
          'CloseHandle',
        );
    final name = path.toNativeUtf16();
    try {
      final handle = create(name, 0x80000000, 0, nullptr, 3, 0x80, 0);
      if (handle == -1) return false;
      close(handle);
      return true;
    } finally {
      malloc.free(name);
    }
  }
}

class ClosedObsFile {
  final String path;
  final String recordingId;
  final int sequence;

  /// UTC estimates from received engine events, never pipeline timestamps.
  final DateTime observedStartUtc;
  final DateTime observedEndUtc;
  final bool recovered;
  const ClosedObsFile({
    required this.path,
    required this.recordingId,
    required this.sequence,
    required this.observedStartUtc,
    required this.observedEndUtc,
    required this.recovered,
  });
  String get id => '$recordingId:$sequence';
  Map<String, dynamic> toJson() => {
    'path': path,
    'recordingId': recordingId,
    'sequence': sequence,
    'observedStartUtc': observedStartUtc.toIso8601String(),
    'observedEndUtc': observedEndUtc.toIso8601String(),
    'recovered': recovered,
    'timingSource': 'obs_event_observation',
    'timingConfidence': 'estimated',
  };
  factory ClosedObsFile.fromJson(Map<String, dynamic> json) => ClosedObsFile(
    path: json['path'] as String,
    recordingId: json['recordingId'] as String,
    sequence: json['sequence'] as int,
    observedStartUtc: DateTime.parse(
      json['observedStartUtc'] as String,
    ).toUtc(),
    observedEndUtc: DateTime.parse(json['observedEndUtc'] as String).toUtc(),
    recovered: json['recovered'] == true,
  );
}

class ObsFinalizedRecording {
  final String recordingId;
  final int knownSegmentCount;
  final bool completeSequence;
  final DateTime observedEndUtc;
  const ObsFinalizedRecording({
    required this.recordingId,
    required this.knownSegmentCount,
    required this.completeSequence,
    required this.observedEndUtc,
  });
  int? get expectedSegmentCount => completeSequence ? knownSegmentCount : null;
  Map<String, dynamic> toJson() => {
    'schemaVersion': 1,
    'recordingId': recordingId,
    'knownSegmentCount': knownSegmentCount,
    'expectedSegmentCount': expectedSegmentCount,
    'completeSequence': completeSequence,
    'observedEndUtc': observedEndUtc.toIso8601String(),
  };
  factory ObsFinalizedRecording.fromJson(Map<String, dynamic> json) =>
      ObsFinalizedRecording(
        recordingId: json['recordingId'] as String,
        knownSegmentCount: json['knownSegmentCount'] as int,
        completeSequence: json['completeSequence'] == true,
        observedEndUtc: DateTime.parse(
          json['observedEndUtc'] as String,
        ).toUtc(),
      );
}

/// Durable OBS completed-file outbox. The consumer must acknowledge only AFTER
/// its own durable media ingest/transfer transaction. Re-delivery is intentional.
///
/// Call start() before any StartRecord, then begin(recordingId) before that
/// mutation. On rotation only the PREVIOUS file becomes a candidate; the new
/// output path is never published while active. Default production close probe
/// uses Win32 exclusive-open; an injected probe is for automated tests only.
class ObsRecordingFiles {
  final ObsClient client;
  Directory recordingDirectory;
  final Set<String> _allowedRecordingRoots = {};
  final Directory journalDirectory;
  final File? nativePolicyFile;
  final Map<String, String> _nativeGenerations = {};
  final Map<String, int> _nativeAppliedRevisions = {};
  final Set<String> _ingestedIds = {};
  final Map<String, String> _ingestedPaths = {};
  final Map<String, String> _nativePathProofs = {};
  final Set<String> _nativePoisoned = {};
  final Set<String> _nativeWarnings = {};
  final Set<String> _nativeStopped = {};
  final Map<String, DateTime> _nativeFinalWait = {};
  final ClosedFileProbe _probe;
  final void Function(Object error) onError;
  final _closed = StreamController<ClosedObsFile>.broadcast();
  final _finalized = StreamController<ObsFinalizedRecording>.broadcast();
  final Map<String, ObsFinalizedRecording> _pendingFinalized = {};
  final Set<String> _finalizedDelivered = {};
  bool _continuityKnown = false;
  bool _sawStarted = false;
  final Map<String, ClosedObsFile> _pending = {};
  final Set<String> _delivered = {};
  final Map<String, DateTime> _waitingSince = {};
  final Set<String> _waitingReported = {};
  StreamSubscription<ObsEvent>? _subscription;
  Timer? _timer;
  Future<void> _work = Future.value();
  String? _recordingId;
  String? _activePath;
  DateTime? _observedStart;
  int _sequence = 0;
  int _revision = 0;
  bool _started = false;
  bool _loadedFromDisk = false;
  bool _timerRunning = false;
  bool _identityNeedsFreshHeartbeat = true;
  String? _locallyArmedId;
  bool _journalDirty = false;
  bool _disposed = false;

  ObsRecordingFiles(
    this.client, {
    required this.recordingDirectory,
    required this.journalDirectory,
    this.nativePolicyFile,
    required this.onError,
    ClosedFileProbe? closeProbe,
  }) : _probe = closeProbe ?? WindowsClosedFileProbe();
  Stream<ClosedObsFile> get closedFiles => _closed.stream;
  Stream<ObsFinalizedRecording> get finalizedRecordings => _finalized.stream;
  String? get currentRecordingId => _recordingId;
  bool get hasArmedRecording => _recordingId != null;

  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _work.then((_) => operation());
    _work = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        onError(error);
      },
    );
    return result;
  }

  Future<void> start() async {
    if (_started) return;
    if (_disposed) throw StateError('Completed-file observer is disposed.');
    await journalDirectory.create(recursive: true);
    _allowedRecordingRoots.add(
      p.normalize(p.absolute(recordingDirectory.path)),
    );
    await _load();
    _subscription = client.events.listen((event) {
      if (!{
        'Connected',
        'Disconnected',
        'RecordStateChanged',
        'RecordFileChanged',
      }.contains(event.type))
        return;
      unawaited(_serial(() => _event(event)).catchError((Object _) {}));
    });
    _started = true;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed || _timerRunning) return;
      _timerRunning = true;
      unawaited(
        _serial(
          _publishReady,
        ).whenComplete(() => _timerRunning = false).catchError((Object _) {}),
      );
    });
    if (client.connected) await _serial(_reconcile);
  }

  /// Read-only native checkpoint recovery, also used automatically on reconnect.
  /// No recording output is started, stopped or reconfigured by this operation.
  Future<void> recoverNativeJournals() => _serial(_reconcile);

  /// Arms durable recording identity before issuing StartRecord. Does not record.
  Future<void> begin(String recordingId) => _serial(() async {
    if (!_started || _disposed)
      throw StateError('Start the completed-file observer first.');
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(recordingId))
      throw ArgumentError('Invalid recording identity.');
    await client.connect();
    if ((await client.refreshState()).recording) {
      if (_recordingId == recordingId) return;
      throw const ObsException(
        'A recording is already running. Recover it before starting another.',
      );
    }
    if (_activePath != null) {
      await _finish(_activePath!, DateTime.now().toUtc(), recovered: true);
    }
    _recordingId = recordingId;
    _locallyArmedId = recordingId;
    _activePath = null;
    _observedStart = null;
    _sequence = 0;
    _continuityKnown = true;
    _sawStarted = false;
    if (nativePolicyFile != null) {
      final random = math.Random.secure();
      _nativeGenerations[recordingId] = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      _nativeAppliedRevisions.remove(recordingId);
    }
    await _save();
    await _armNativePolicy(recordingId);
  });

  /// A deliberate local folder selection. Existing roots remain authorised for
  /// journaled files, so moving new capture never abandons pending old footage.
  Future<void> changeRecordingDirectory(Directory next) => _serial(() async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop recording and streaming before changing the recording folder.',
      );
    if (!p.isAbsolute(next.path))
      throw ArgumentError('Choose an absolute recording folder.');
    await next.create(recursive: true);
    final resolved = await next.resolveSymbolicLinks();
    if (p.dirname(resolved) == resolved)
      throw ArgumentError('Choose a folder rather than the root of a drive.');
    _allowedRecordingRoots.add(
      p.normalize(p.absolute(recordingDirectory.path)),
    );
    _allowedRecordingRoots.add(p.normalize(resolved));
    await client.request('SetRecordDirectory', {'recordDirectory': resolved});
    recordingDirectory = Directory(resolved);
    await _save();
  });

  Future<void> acknowledge(ClosedObsFile file) => _serial(() async {
    if (_pending[file.id]?.path != file.path) return;
    _pending.remove(file.id);
    _ingestedIds.add(file.id);
    _ingestedPaths[file.id] = file.path;
    _delivered.remove(file.id);
    _waitingSince.remove(file.id);
    _waitingReported.remove(file.id);
    await _save();
    await _publishReady();
  });

  Future<void> acknowledgeFinalized(String recordingId) => _serial(() async {
    if (_pendingFinalized[recordingId]?.completeSequence == true) {
      _nativeGenerations.remove(recordingId);
      _nativeAppliedRevisions.remove(recordingId);
      _nativeStopped.remove(recordingId);
      _nativeFinalWait.remove(recordingId);
      _ingestedIds.removeWhere((id) => id.startsWith('$recordingId:'));
      _ingestedPaths.removeWhere((id, _) => id.startsWith('$recordingId:'));
      _nativePathProofs.removeWhere((id, _) => id.startsWith('$recordingId:'));
      _nativePoisoned.remove(recordingId);
    }
    _pendingFinalized.remove(recordingId);
    _finalizedDelivered.remove(recordingId);
    await _save();
  });

  void _markFinalized(DateTime end, {bool recovered = false}) {
    if (_recordingId == null || _sequence == 0) return;
    _pendingFinalized[_recordingId!] = ObsFinalizedRecording(
      recordingId: _recordingId!,
      knownSegmentCount: _sequence,
      completeSequence:
          _continuityKnown &&
          _sawStarted &&
          !recovered &&
          !_nativePoisoned.contains(_recordingId),
      observedEndUtc: end,
    );
  }

  Future<void> _event(ObsEvent event) async {
    if (_disposed) return;
    final now = DateTime.now().toUtc();
    if (event.type == 'Disconnected') {
      _locallyArmedId = null;
      _identityNeedsFreshHeartbeat = true;
    }
    if (event.type == 'Disconnected' && _activePath != null) {
      _continuityKnown = false;
      await _save();
    }
    if (event.type == 'Connected') {
      await _reconcile();
      return;
    }
    if (event.type == 'RecordStateChanged') {
      final outputState = event.data['outputState'];
      final path = event.data['outputPath'] as String?;
      if (outputState == 'OBS_WEBSOCKET_OUTPUT_STARTED') {
        if (_recordingId == null) {
          onError(
            const ObsException(
              'An existing recording needs recovery before automatic sharing.',
            ),
          );
          return;
        }
        if (path == null || !await _allowed(path)) {
          onError(
            const ObsException(
              'OBS did not provide a safe recording path. Automatic sharing is paused.',
            ),
          );
          return;
        }
        _activePath = path;
        _sawStarted = true;
        _observedStart = now;
        await _save();
      } else if (outputState == 'OBS_WEBSOCKET_OUTPUT_STOPPED') {
        if (_recordingId == null) return;
        final stoppedPath = _activePath ?? (_sawStarted ? path : null);
        if (stoppedPath != null)
          await _finish(stoppedPath, now);
        else
          onError(
            const ObsException(
              'The recorder did not create a usable recording. Previous recordings have been kept.',
            ),
          );
        _markFinalized(now);
        _activePath = null;
        _recordingId = null;
        _observedStart = null;
        await _save();
      }
    } else if (event.type == 'RecordFileChanged') {
      final next = event.data['newOutputPath'] as String?;
      if (_recordingId == null || next == null || !await _allowed(next)) return;
      final previous = _activePath;
      if (previous == next) return;
      if (previous != null) await _finish(previous, now);
      _activePath = next;
      _observedStart = now;
      await _save();
    }
    await _publishReady();
  }

  Future<void> _reconcile() async {
    // GetRecordStatus has no output path. Never guess an active filename from a
    // directory scan; only journaled STARTED/file-changed paths are trusted.
    final state = await client.refreshState();
    await _syncNativeActiveIdentity();
    await _replayNativeJournals();
    if (!state.recording && _activePath != null && _recordingId != null) {
      await _finish(_activePath!, DateTime.now().toUtc(), recovered: true);
      _markFinalized(DateTime.now().toUtc(), recovered: true);
      _activePath = null;
      _recordingId = null;
      _observedStart = null;
      await _save();
    }
    await _publishReady();
  }

  Future<void> _syncNativeActiveIdentity() async {
    final policy = nativePolicyFile;
    if (policy == null || client.state?.recording != true) return;
    if (_recordingId != null && _recordingId == _locallyArmedId) return;
    Map<String, dynamic>? native;
    if (_identityNeedsFreshHeartbeat) {
      final file = File('${policy.path}.heartbeat');
      var initialSequence = -1;
      String? initialSession;
      try {
        final first = jsonDecode(await file.readAsString()) as Map;
        initialSequence = (first['heartbeatSequence'] as num?)?.toInt() ?? -1;
        initialSession = first['obsSessionNonce'] as String?;
      } on Object {
        /* Wait for a current native session below. */
      }
      for (var attempt = 0; attempt < 15; attempt++) {
        try {
          final next =
              jsonDecode(await file.readAsString()) as Map<String, dynamic>;
          if (DateTime.now()
                      .difference(await file.lastModified())
                      .inMilliseconds
                      .abs() <
                  3500 &&
              next['obsSessionNonce'] is String &&
              next['heartbeatSequence'] is int &&
              ((next['obsSessionNonce'] as String) != initialSession ||
                  (next['heartbeatSequence'] as int) > initialSequence)) {
            _identityNeedsFreshHeartbeat = false;
            break;
          }
        } on Object {
          /* Native atomic checkpoint may be rotating. */
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    try {
      final file = File('${policy.path}.heartbeat');
      if (!_identityNeedsFreshHeartbeat &&
          await file.exists() &&
          await file.length() < 65536 &&
          DateTime.now()
                  .difference(await file.lastModified())
                  .inMilliseconds
                  .abs() <
              3500) {
        native = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      }
    } on Object {
      /* An unavailable identity never authorises another recording. */
    }
    final id = native?['activeRecordingId'],
        generation = native?['activeGeneration'];
    if (native?['schemaVersion'] == 1 &&
        id is String &&
        id.isNotEmpty &&
        _nativeGenerations[id] == generation) {
      if (_recordingId != id) {
        _recordingId = id;
        _activePath = null;
        _observedStart = null;
        _sequence = 0;
      }
      return;
    }
    if (_loadedFromDisk || _locallyArmedId == null) {
      _recordingId = null;
      _activePath = null;
      _observedStart = null;
      _continuityKnown = false;
      if (_nativeWarnings.add('unknown-active'))
        onError(
          const ObsException(
            'An existing recording has no confirmed application identity. It keeps saving locally; automatic sharing of new files is paused.',
          ),
        );
    }
  }

  Future<void> _armNativePolicy(String recordingId) async {
    final policy = nativePolicyFile;
    if (policy == null) return;
    await Directory(
      p.join(policy.parent.path, 'native-recordings'),
    ).create(recursive: true);
    await NativeRecordingPolicy.update(policy, {
      'recordingId': recordingId,
      'generation': _nativeGenerations[recordingId],
    });
  }

  /// Native OBS remains the journal writer while Flutter is absent. Each native
  /// checkpoint is generation-verified and never bypasses file-close/media gates.
  Future<void> _replayNativeJournals() async {
    final policy = nativePolicyFile;
    if (policy == null || _nativeGenerations.isEmpty) return;
    var changed = false;
    for (final identity in _nativeGenerations.entries.toList()) {
      if (_nativePoisoned.contains(identity.key)) continue;
      Map<String, dynamic>? latest;
      final path = p.join(
        policy.parent.path,
        'native-recordings',
        '${identity.key}.json',
      );
      for (final candidate in [File(path), File('$path.bak')]) {
        try {
          if (!await candidate.exists()) continue;
          if (await candidate.length() > 16 * 1024 * 1024)
            throw const FormatException('Oversized native journal.');
          final value =
              jsonDecode(await candidate.readAsString())
                  as Map<String, dynamic>;
          if (value['schemaVersion'] != 1 ||
              value['recordingId'] != identity.key ||
              value['generation'] != identity.value ||
              value['revision'] is! int ||
              value['nextSequence'] is! int ||
              value['closedSegments'] is! List ||
              value['activePath'] is! String ||
              value['captureStopped'] is! bool)
            continue;
          final closed = value['closedSegments'] as List;
          if (closed.length > 20000 || value['nextSequence'] != closed.length)
            continue;
          var valid = true;
          final seenPaths = <String>{};
          for (var index = 0; index < closed.length; index++) {
            final item = closed[index] as Map<String, dynamic>;
            if (item['sequence'] != index ||
                item['path'] is! String ||
                !await _allowed(item['path'] as String) ||
                !seenPaths.add(p.normalize(item['path'] as String))) {
              valid = false;
              break;
            }
            DateTime.parse(item['observedStartUtc'] as String);
            DateTime.parse(item['observedEndUtc'] as String);
          }
          if ((value['activePath'] as String).isNotEmpty &&
              (seenPaths.contains(p.normalize(value['activePath'] as String)) ||
                  value['captureStopped'] == true))
            valid = false;
          if (value['completeSequence'] == true &&
              value['captureStopped'] == false &&
              (value['activePath'] as String).isEmpty)
            valid = false;
          if (!valid ||
              ((value['activePath'] as String).isNotEmpty &&
                  !await _allowed(value['activePath'] as String)))
            continue;
          if (value['captureStopped'] == true)
            DateTime.parse(value['observedEndUtc'] as String);
          if (latest == null ||
              (value['revision'] as int) > (latest['revision'] as int))
            latest = value;
        } on Object catch (_) {
          /* Try the atomically retained previous checkpoint. */
        }
      }
      if (latest == null ||
          (latest['revision'] as int) <=
              (_nativeAppliedRevisions[identity.key] ?? -1))
        continue;
      final closed = latest['closedSegments'] as List;
      var conflict = _nativePoisoned.contains(identity.key);
      final identities = <String, String>{};
      for (final raw in closed) {
        final item = raw as Map<String, dynamic>;
        identities['${identity.key}:${item['sequence']}'] =
            item['path'] as String;
      }
      for (final proof in _nativePathProofs.entries.where(
        (entry) => entry.key.startsWith('${identity.key}:'),
      )) {
        if (identities[proof.key] == null ||
            !p.equals(proof.value, identities[proof.key]!))
          conflict = true;
      }
      for (final entry in identities.entries) {
        final acknowledged = _ingestedIds.contains(entry.key);
        final ingestedPath = _ingestedPaths[entry.key];
        final pending = _pending[entry.key];
        if ((acknowledged &&
                (ingestedPath == null ||
                    !p.equals(ingestedPath, entry.value))) ||
            (pending != null && !p.equals(pending.path, entry.value)))
          conflict = true;
      }
      if (conflict) {
        _nativePoisoned.add(identity.key);
        if (_recordingId == identity.key) _continuityKnown = false;
        final previous = _pendingFinalized[identity.key];
        if (previous != null)
          _pendingFinalized[identity.key] = ObsFinalizedRecording(
            recordingId: previous.recordingId,
            knownSegmentCount: previous.knownSegmentCount,
            completeSequence: false,
            observedEndUtc: previous.observedEndUtc,
          );
        if (_nativeWarnings.add('conflict:${identity.key}'))
          onError(
            const ObsException(
              'Native recording sequence metadata conflicts with the local index. Completion cannot be verified. Originals are kept for recovery.',
            ),
          );
        changed = true;
        continue;
      }
      _nativePathProofs.addAll(identities);
      for (final raw in closed) {
        final item = raw as Map<String, dynamic>;
        final sequence = item['sequence'] as int,
            id = '${identity.key}:${item['sequence']}';
        if (_ingestedIds.contains(id)) continue;
        final file = ClosedObsFile(
          path: item['path'] as String,
          recordingId: identity.key,
          sequence: sequence,
          observedStartUtc: DateTime.parse(
            item['observedStartUtc'] as String,
          ).toUtc(),
          observedEndUtc: DateTime.parse(
            item['observedEndUtc'] as String,
          ).toUtc(),
          recovered: true,
        );
        final pending = _pending[id];
        if (pending != null && pending.path != file.path) {
          onError(
            const ObsException(
              'Native recording sequence metadata conflicts with the local index. Originals are kept for recovery.',
            ),
          );
          continue;
        }
        _pending[id] = pending ?? file;
      }
      final complete =
          latest['completeSequence'] == true &&
          latest['startedObserved'] == true;
      if (_recordingId == identity.key) {
        _sequence = latest['nextSequence'] as int;
        _activePath = (latest['activePath'] as String).isEmpty
            ? null
            : latest['activePath'] as String;
        _observedStart = DateTime.tryParse(
          latest['activeObservedStartUtc'] as String? ?? '',
        )?.toUtc();
        _continuityKnown = complete;
        _sawStarted = latest['startedObserved'] == true;
      }
      if (latest['captureStopped'] == true && closed.isNotEmpty) {
        _nativeStopped.add(identity.key);
        _pendingFinalized[identity.key] = ObsFinalizedRecording(
          recordingId: identity.key,
          knownSegmentCount: closed.length,
          completeSequence: complete,
          observedEndUtc: DateTime.parse(
            latest['observedEndUtc'] as String,
          ).toUtc(),
        );
        _finalizedDelivered.remove(identity.key);
        if (_recordingId == identity.key) {
          _recordingId = null;
          _activePath = null;
          _observedStart = null;
        }
      }
      _nativeAppliedRevisions[identity.key] = latest['revision'] as int;
      changed = true;
    }
    if (changed) await _save();
  }

  Future<bool> _allowed(String path) async {
    if (!p.isAbsolute(path) || path.contains('\u0000')) return false;
    final candidate = p.normalize(path);
    final roots = {
      ..._allowedRecordingRoots,
      p.normalize(p.absolute(recordingDirectory.path)),
    };
    if (!roots.any((root) => p.isWithin(root, candidate))) return false;
    if (!{
      '.mkv',
      '.mp4',
      '.mov',
    }.contains(p.extension(candidate).toLowerCase()))
      return false;
    // File may not exist at the instant OBS announces STARTED/newOutputPath.
    // Resolve existing links at publication, after it exists, rather than here.
    return true;
  }

  Future<void> _finish(
    String path,
    DateTime observedEnd, {
    bool recovered = false,
  }) async {
    if (_recordingId == null || !await _allowed(path)) return;
    // Repeated stop events must not enqueue a previously queued path twice.
    if (_pending.values.any(
      (item) => item.path == path && item.recordingId == _recordingId,
    ))
      return;
    final file = ClosedObsFile(
      path: path,
      recordingId: _recordingId!,
      sequence: _sequence++,
      observedStartUtc: _observedStart ?? observedEnd,
      observedEndUtc: observedEnd,
      recovered: recovered,
    );
    _pending[file.id] = file;
    // Caller commits the outbox and next active path together in one journal.
  }

  Future<void> _publishReady() async {
    await _syncNativeActiveIdentity();
    await _replayNativeJournals();
    if (_journalDirty) await _save();
    for (final file in _pending.values.toList()) {
      if (_delivered.contains(file.id) || file.path == _activePath) continue;
      if (!await _allowed(file.path)) continue;
      _waitingSince.putIfAbsent(file.id, () => DateTime.now());
      try {
        final source = File(file.path);
        if (!await source.exists() || await source.length() == 0) {
          _reportWaiting(file);
          continue;
        }
        final realPath = await source.resolveSymbolicLinks();
        var contained = false;
        for (final root in {
          ..._allowedRecordingRoots,
          p.normalize(p.absolute(recordingDirectory.path)),
        }) {
          try {
            final realRoot = await Directory(root).resolveSymbolicLinks();
            if (p.isWithin(realRoot, realPath)) {
              contained = true;
              break;
            }
          } on FileSystemException {
            /* An old external drive may be offline. */
          }
        }
        if (!contained) {
          onError(
            const ObsException(
              'A recording path escaped its folder. Automatic sharing is paused.',
            ),
          );
          continue;
        }
        if (!await _probe.isClosed(realPath)) {
          _reportWaiting(file);
          continue;
        }
        _waitingSince.remove(file.id);
        _waitingReported.remove(file.id);
        if (!_closed.hasListener) continue;
        _delivered.add(file.id);
        _closed.add(file);
      } on FileSystemException catch (_) {
        // Antivirus locks, missing external drives and incomplete flushes may be
        // temporary. Preserve the outbox; the next tick/restart retries.
        _reportWaiting(file);
      }
    }
    // Publish final count only after every known file was closed, validated and
    // acknowledged by downstream durable ingest. Unknown event continuity never
    // claims a complete remote sequence.
    for (final finalization in _pendingFinalized.values.toList()) {
      if (!finalization.completeSequence &&
          _nativeGenerations.containsKey(finalization.recordingId) &&
          !_nativeStopped.contains(finalization.recordingId) &&
          !_nativePoisoned.contains(finalization.recordingId)) {
        final waiting = _nativeFinalWait.putIfAbsent(
          finalization.recordingId,
          () => DateTime.now(),
        );
        if (DateTime.now().difference(waiting) < const Duration(seconds: 5))
          continue;
      }
      if (_finalizedDelivered.contains(finalization.recordingId) ||
          _pending.values.any(
            (file) => file.recordingId == finalization.recordingId,
          ) ||
          !_finalized.hasListener)
        continue;
      _finalizedDelivered.add(finalization.recordingId);
      _finalized.add(finalization);
    }
  }

  void _reportWaiting(ClosedObsFile file) {
    final started = _waitingSince[file.id];
    if (started != null &&
        DateTime.now().difference(started) >= const Duration(seconds: 30) &&
        _waitingReported.add(file.id)) {
      onError(
        const ObsException(
          'A completed segment is waiting for its recording file to close or become available. Originals are kept; sharing will retry automatically.',
        ),
      );
    }
  }

  Future<void> _save() async {
    _journalDirty = true;
    final revision = ++_revision;
    final target = File(
      p.join(journalDirectory.path, 'obs-files.${revision % 2}.json'),
    );
    final next = File('${target.path}.next');
    await next.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'revision': revision,
        'recordingId': _recordingId,
        'activePath': _activePath,
        'observedStartUtc': _observedStart?.toIso8601String(),
        'sequence': _sequence,
        'pending': _pending.values.map((file) => file.toJson()).toList(),
        'continuityKnown': _continuityKnown,
        'allowedRecordingRoots': _allowedRecordingRoots.toList(),
        'nativeGenerations': _nativeGenerations,
        'nativeAppliedRevisions': _nativeAppliedRevisions,
        'ingestedIds': _ingestedIds.toList(),
        'ingestedPaths': _ingestedPaths,
        'nativePathProofs': _nativePathProofs,
        'nativePoisoned': _nativePoisoned.toList(),
        'finalized': _pendingFinalized.values
            .map((item) => item.toJson())
            .toList(),
      }),
      flush: true,
    );
    await next.rename(target.path);
    _journalDirty = false;
  }

  Future<void> _load() async {
    Map<String, dynamic>? latest;
    for (var slot = 0; slot < 2; slot++) {
      try {
        final file = File(
          p.join(journalDirectory.path, 'obs-files.$slot.json'),
        );
        if (!await file.exists()) continue;
        if (await file.length() > 8 * 1024 * 1024)
          throw const FormatException('Oversized journal');
        final decoded =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        if (decoded['schemaVersion'] != 1 ||
            decoded['revision'] is! int ||
            decoded['pending'] is! List) {
          throw const FormatException('Invalid journal');
        }
        if (decoded['sequence'] is! int ||
            (decoded['sequence'] as int) < 0 ||
            (decoded['recordingId'] != null &&
                decoded['recordingId'] is! String) ||
            (decoded['activePath'] != null &&
                decoded['activePath'] is! String) ||
            (decoded['observedStartUtc'] != null &&
                decoded['observedStartUtc'] is! String)) {
          throw const FormatException('Invalid active recording metadata');
        }
        if (decoded['observedStartUtc'] != null)
          DateTime.parse(decoded['observedStartUtc'] as String);
        // Parse all entries before treating the slot as recoverable.
        for (final item in decoded['pending'] as List) {
          ClosedObsFile.fromJson(item as Map<String, dynamic>);
        }
        for (final item in (decoded['finalized'] as List? ?? const [])) {
          ObsFinalizedRecording.fromJson(item as Map<String, dynamic>);
        }
        if (latest == null ||
            (decoded['revision'] as int) > (latest['revision'] as int))
          latest = decoded;
      } on Object catch (_) {
        onError(
          const ObsException(
            'A recording recovery journal could not be read. The other journal will be tried.',
          ),
        );
      }
    }
    if (latest == null) return;
    _loadedFromDisk = true;
    for (final raw in (latest['allowedRecordingRoots'] as List? ?? const [])) {
      if (raw is String &&
          p.isAbsolute(raw) &&
          p.dirname(raw) != raw &&
          raw.length <= 32767) {
        _allowedRecordingRoots.add(p.normalize(raw));
      }
    }
    for (final entry
        in (latest['nativeGenerations'] as Map<String, dynamic>? ?? {})
            .entries) {
      if (RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(entry.key) &&
          entry.value is String &&
          RegExp(r'^[a-f0-9]{32}$').hasMatch(entry.value as String))
        _nativeGenerations[entry.key] = entry.value as String;
    }
    for (final entry
        in (latest['nativeAppliedRevisions'] as Map<String, dynamic>? ?? {})
            .entries) {
      if (_nativeGenerations.containsKey(entry.key) && entry.value is int)
        _nativeAppliedRevisions[entry.key] = entry.value as int;
    }
    _ingestedIds.addAll(
      (latest['ingestedIds'] as List? ?? const []).whereType<String>(),
    );
    for (final entry
        in (latest['ingestedPaths'] as Map<String, dynamic>? ?? {}).entries) {
      if (entry.value is String)
        _ingestedPaths[entry.key] = entry.value as String;
    }
    for (final entry
        in (latest['nativePathProofs'] as Map<String, dynamic>? ?? {})
            .entries) {
      if (entry.value is String)
        _nativePathProofs[entry.key] = entry.value as String;
    }
    _nativePoisoned.addAll(
      (latest['nativePoisoned'] as List? ?? const []).whereType<String>(),
    );
    _revision = latest['revision'] as int;
    // A UI/process restart may have missed native automatic splits.
    _continuityKnown = false;
    for (final item in (latest['finalized'] as List? ?? const [])) {
      final finalization = ObsFinalizedRecording.fromJson(
        item as Map<String, dynamic>,
      );
      _pendingFinalized[finalization.recordingId] = finalization;
    }
    _recordingId = latest['recordingId'] as String?;
    _activePath = latest['activePath'] as String?;
    _observedStart = latest['observedStartUtc'] == null
        ? null
        : DateTime.parse(latest['observedStartUtc'] as String).toUtc();
    _sequence = latest['sequence'] as int;
    for (final item in latest['pending'] as List) {
      final file = ClosedObsFile.fromJson(item as Map<String, dynamic>);
      if (await _allowed(file.path)) _pending[file.id] = file;
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    await _subscription?.cancel();
    await _work;
    await _closed.close();
    await _finalized.close();
  }
}
