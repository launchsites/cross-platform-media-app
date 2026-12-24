library;

export 'broadcast.dart';
export 'native_licenses.dart';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_windows/studio_windows.dart';
import 'package:studio_apple/studio_apple.dart';

export 'package:studio_apple/studio_apple.dart'
    show appleCapturePreviewViewType;

class AppleRecordingEngine
    implements RecordingEngine, AudioInputEngine, RecordingRecoveryEngine {
  static const channel = MethodChannel(appleCaptureMethodChannel);
  static const capturePermissionPrompt =
      'Allow camera and microphone access in Settings to use a capture card.';
  int segmentSeconds = 300;
  void setSegmentDuration(Duration duration) {
    if (![60, 120, 300].contains(duration.inSeconds) ||
        duration.inMilliseconds % 1000 != 0)
      throw ArgumentError('Choose one, two or five minute segments.');
    segmentSeconds = duration.inSeconds;
  }

  Future<void> setQuality(String value) =>
      channel.invokeMethod<void>('setRecordingQuality', {'quality': value});
  Future<void> configureStreamOverlay({
    required String kind,
    String? text,
    String? imagePath,
    double x = 0.03,
    double y = 0.03,
    double width = 0.35,
    double height = 0.18,
    double opacity = 1,
  }) => channel.invokeMethod<void>('configureStreamOverlay', {
    'kind': kind,
    if (text != null) 'text': text,
    if (imagePath != null) 'imagePath': imagePath,
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'opacity': opacity,
  });
  Future<void> setStreamOverlayLayers(List<Map<String, Object?>> layers) =>
      channel.invokeMethod<void>('configureStreamOverlays', {'layers': layers});
  Future<void> updateStreamOverlayText(String id, String text) => channel
      .invokeMethod<void>('updateStreamOverlay', {'id': id, 'text': text});
  Future<void> removeStreamOverlay() =>
      channel.invokeMethod<void>('removeStreamOverlay');
  static Future<(List<double>, double)> audioSamples(
    String path,
    num startSeconds,
  ) async {
    final result = await channel
        .invokeMapMethod<String, dynamic>('audioSamples', {
          'path': path,
          'startSeconds': startSeconds,
          'durationSeconds': 60,
          'sampleRate': 8000,
          'audioTrackIndex': 0,
        });
    final bytes = result?['samples'];
    if (bytes is Float32List) {
      if (bytes.length > 480000)
        throw StateError('Audio analysis is too large.');
      return (bytes, (result?['actualStartSeconds'] as num).toDouble());
    }
    if (bytes is! Uint8List ||
        bytes.lengthInBytes % 4 != 0 ||
        bytes.lengthInBytes > 1920000)
      throw StateError('Common audio is unavailable.');
    final data = ByteData.sublistView(bytes);
    return (
      [
        for (var i = 0; i < bytes.lengthInBytes; i += 4)
          data.getFloat32(i, Endian.little),
      ],
      (result?['actualStartSeconds'] as num).toDouble(),
    );
  }

  static Future<void> setTransferActivity(bool active) =>
      channel.invokeMethod<void>('setTransferActivity', {'active': active});
  static Future<Map<String, dynamic>> prepareEditingExport(
    Map<String, dynamic> request,
  ) async =>
      await channel.invokeMapMethod<String, dynamic>(
        'prepareEditingExport',
        request,
      ) ??
      (throw StateError('The native exporter returned no output.'));
  static Future<void> cancelEditingExport(String operationId) => channel
      .invokeMethod<void>('cancelEditingExport', {'operationId': operationId});
  static Future<Uint8List?> recentGameFrame(
    String recordingId,
    Duration position,
  ) async {
    if (recordingId.isEmpty || position.isNegative) return null;
    final bytes = await channel.invokeMethod<Uint8List>('recentGameFrame', {
      'recordingId': recordingId,
      'timeSeconds': position.inMicroseconds / Duration.microsecondsPerSecond,
    });
    return bytes == null || bytes.isEmpty || bytes.length > 48 * 1024
        ? null
        : bytes;
  }

  static Future<String?> thumbnail(
    String path, {
    Duration position = const Duration(seconds: 2),
    bool cacheOnly = false,
    int maxWidth = 640,
    double? maxTimeErrorSeconds,
  }) async {
    final result = await channel.invokeMapMethod<String, dynamic>('thumbnail', {
      'path': path,
      'maxWidth': maxWidth,
      'timeSeconds': position.inMicroseconds / Duration.microsecondsPerSecond,
      'cacheOnly': cacheOnly,
    });
    if (maxTimeErrorSeconds != null) {
      final actual = result?['actualTimeSeconds'];
      final requested =
          position.inMicroseconds / Duration.microsecondsPerSecond;
      if (actual is! num ||
          !actual.isFinite ||
          (actual - requested).abs() > maxTimeErrorSeconds) {
        return null;
      }
    }
    return result?['path'] as String?;
  }

  static Future<Map<String, dynamic>> recoverEditingExports(
    String operationId,
  ) async =>
      await channel.invokeMapMethod<String, dynamic>('recoverEditingExports', {
        'operationId': operationId,
      }) ??
      {};
  static Future<void> discardEditingExport(
    String operationId,
    String exportId,
  ) => channel.invokeMethod<void>('discardEditingExport', {
    'operationId': operationId,
    'exportId': exportId,
  });

  static Future<Map<String, dynamic>> splitFinishedMedia({
    required String operationId,
    required String path,
    required int maximumBytes,
    String? expectedSha256,
  }) async =>
      await channel.invokeMapMethod<String, dynamic>('splitFinishedMedia', {
        'operationId': operationId,
        'exportId': operationId,
        'path': path,
        'maxBytes': maximumBytes,
        'segmentSeconds': 300,
        if (expectedSha256 != null) 'expectedSha256': expectedSha256,
      }) ??
      (throw StateError('The native video split returned no completed files.'));
  static Future<void> cancelFinishedMediaSplit(String operationId) =>
      channel.invokeMethod<void>('cancelFinishedMediaSplit', {
        'operationId': operationId,
      });

  static Future<void> deleteLocalRecording(String recordingId) => channel
      .invokeMethod<void>('deleteLocalRecording', {'recordingId': recordingId});

  static Future<int> saveEditingVideos(String path) async =>
      await channel.invokeMethod<int>('saveEditingVideos', {'path': path}) ??
      (throw StateError('Photos did not confirm the save.'));

  static Future<void> shareSavedFile(String path) =>
      channel.invokeMethod<void>('shareFile', {'path': path});

  /// Structural AVFoundation metadata validation; this does not fully decode a file.
  static Future<Map<String, dynamic>> validateFile(
    String path, {
    String? operationId,
  }) async {
    final metadata = await channel.invokeMapMethod<String, dynamic>(
      'validateFile',
      {'path': path, if (operationId != null) 'operationId': operationId},
    );
    if (metadata == null || metadata['playable'] != true) {
      throw StateError('This shared video did not pass media validation.');
    }
    return metadata;
  }

  static Future<void> cancelFileValidation(String operationId) => channel
      .invokeMethod<void>('cancelFileValidation', {'operationId': operationId});

  Map<String, dynamic> diagnostics = {};
  @override
  String? get currentRecordingId {
    final id = diagnostics['recordingId'];
    return (diagnostics['recording'] == true ||
                diagnostics['finishing'] == true) &&
            id is String
        ? id.toLowerCase()
        : null;
  }

  CaptureAudioInput? _selectedAudioInput;
  CaptureSource? _configuredSource;
  CaptureFormat? _configuredFormat;
  double? _configuredFrameRate;
  static final Stream<Map<String, dynamic>> nativeEvents =
      const EventChannel(appleCaptureEventChannel)
          .receiveBroadcastStream()
          .map((data) => Map<String, dynamic>.from(data as Map))
          .asBroadcastStream();
  final Stream<EngineEvent> _events = nativeEvents.map((data) {
    final m = Map<String, dynamic>.from(data);
    final id = m['recordingId'];
    if (id is String && RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(id))
      m['recordingId'] = id.toLowerCase();
    return EngineEvent(m['type'] as String, m);
  });
  static Future<Object?> folderInvoke(
    String method,
    Map<String, Object?> args,
  ) => channel.invokeMethod<Object?>(method, args);
  static Future<Map<String, dynamic>?> pickSharedFolder() =>
      channel.invokeMapMethod<String, dynamic>('folderPick');
  @override
  Stream<EngineEvent> get events => _events;
  bool _streamingSupported = false;
  @override
  bool get supportsStreaming => _streamingSupported;
  @override
  Future<void> connect() async {
    if (await channel.invokeMethod<bool>('requestPermissions') != true) {
      throw StateError(capturePermissionPrompt);
    }
    await channel.invokeListMethod<String>('recover');
  }

  @override
  Future<List<CaptureSource>> sources({bool includeTestCameras = false}) async {
    final result = await channel.invokeListMethod<dynamic>('listSources', {
      'includeTestCameras': includeTestCameras,
    });
    return [
      for (final raw in result ?? [])
        _source(Map<String, dynamic>.from(raw as Map)),
    ];
  }

  CaptureSource _source(Map<String, dynamic> m) => CaptureSource(
    id: m['id'] as String,
    name: m['name'] as String,
    kind: m['kind'] == 'captureCard'
        ? SourceKind.captureCard
        : SourceKind.testCamera,
    formats: [
      for (final raw in m['formats'] as List)
        CaptureFormat(
          index: raw['index'] as int,
          width: raw['width'] as int,
          height: raw['height'] as int,
          frameRates: [
            for (final fps in raw['frameRates'] as List)
              (fps as num).toDouble(),
          ],
        ),
    ],
  );
  @override
  Future<List<CaptureAudioInput>> audioInputs() async {
    final result = await channel.invokeListMethod<dynamic>('audioRoutes');
    return [
      for (final raw in result ?? [])
        CaptureAudioInput(
          id: raw['id'] as String,
          name: raw['name'] as String,
          external: raw['external'] == true,
        ),
    ];
  }

  @override
  Future<void> selectAudioInput(CaptureAudioInput input) async {
    final available = await audioInputs();
    final matching = available.where((candidate) => candidate.id == input.id);
    if (matching.isEmpty) {
      throw StateError(
        'Your selected audio input is unavailable. Choose a replacement.',
      );
    }
    final selected = matching.first;
    if (_configuredSource?.kind == SourceKind.captureCard &&
        !selected.external) {
      throw StateError('Choose your capture card’s USB audio input.');
    }
    final previous = _selectedAudioInput;
    _selectedAudioInput = selected;
    final source = _configuredSource;
    if (source != null) {
      try {
        await selectSource(
          source,
          format: _configuredFormat,
          fps: _configuredFrameRate,
        );
      } catch (_) {
        _selectedAudioInput = previous;
        rethrow;
      }
    }
  }

  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {
    if (format == null || fps == null)
      throw ArgumentError('Choose a supported format.');
    if (source.kind == SourceKind.captureCard &&
        _selectedAudioInput?.external != true) {
      throw StateError(
        'Choose your capture card’s USB audio input before starting the preview.',
      );
    }
    await channel.invokeMethod<void>('configure', {
      'sourceId': source.id,
      'formatIndex': format.index,
      'frameRate': fps,
      if (_selectedAudioInput != null) 'audioInputId': _selectedAudioInput!.id,
    });
    await channel.invokeMethod<void>('startPreview');
    _configuredSource = source;
    _configuredFormat = format;
    _configuredFrameRate = fps;
  }

  @override
  Future<EngineSnapshot> snapshot() async {
    final m = await channel.invokeMapMethod<String, dynamic>('state') ?? {};
    _streamingSupported = m['streamingSupported'] == true;
    diagnostics = m;
    return EngineSnapshot(
      connected: true,
      recording: m['recording'] == true,
      streaming: m['streamingActive'] == true || m['streaming'] == true,
      duration: Duration(
        microseconds: ((m['durationSeconds'] as num? ?? 0) * 1000000).round(),
      ),
    );
  }

  @override
  Future<void> start(String recordingId) => channel.invokeMethod<void>(
    'startRecording',
    {'recordingId': recordingId, 'segmentSeconds': segmentSeconds},
  );
  @override
  Future<void> stop() => channel.invokeMethod<void>('stopRecording');
  @override
  Future<void> dispose() async {} // Never stop an active recording on UI disposal.
}

class WindowsRecordingEngine
    implements RecordingEngine, AudioInputEngine, RecordingRecoveryEngine {
  final ManagedObs managed;
  bool get hasClient => _client != null;
  Future<bool> isPrepared() =>
      File('${managed.rootDirectory}/managed-engine.json').exists();
  @override
  String? get currentRecordingId =>
      _client?.state?.recording == true ? _files?.currentRecordingId : null;
  Directory? _recordingDirectory;
  Directory? get recordingDirectory =>
      _files?.recordingDirectory ?? _recordingDirectory;
  final Directory journalDirectory;
  CaptureFormat? recoveredOutputFormat;
  double? recoveredFrameRate;
  CaptureSource? get recoveredSource {
    final selected = _selected;
    if (selected == null) return null;
    return CaptureSource(
      id: selected.stableId,
      name: selected.label,
      kind: switch (selected.kind) {
        WindowsSourceKind.game => SourceKind.game,
        WindowsSourceKind.window => SourceKind.window,
        WindowsSourceKind.display => SourceKind.display,
        _ => SourceKind.captureCard,
      },
    );
  }

  ObsClient? _client;
  Future<void>? _stateRecovery;
  ObsSourceManager? _sources;
  ObsSegmentController? _segments;
  ObsRecordingFiles? _files;
  final _events = StreamController<EngineEvent>.broadcast();
  StreamSubscription<ObsEvent>? _subscription;
  StreamSubscription<ClosedObsFile>? _fileSubscription;
  final Map<String, WindowsSourceChoice> _choices = {};
  final Map<String, List<ObsCaptureCardFormat>> _cardModes = {};
  final Map<String, ClosedObsFile> _unacknowledgedFiles = {};
  WindowsSourceChoice? _selected;
  bool _sourceUnavailable = false;
  ObsCaptureCardFormat? _selectedCardMode;
  ObsAudioMixer? _mixer;
  ObsRecordingSafety? _safety;
  ObsSourcePreview? _preview;
  ObsOverlayManager? _composition;
  ObsOverlayManager get composition => _composition ??= ObsOverlayManager(
    broadcastClient,
    nativePolicyFile: managed.segmentPolicyFile,
  );
  StreamSubscription<List<ObsAudioLevels>>? _metersSubscription;
  StreamSubscription<ObsCaptureHealth>? _healthSubscription;
  StreamSubscription<Uint8List>? _previewSubscription;
  StreamSubscription<ObsFinalizedRecording>? _finalizedSubscription;
  final Map<String, ObsAudioChoice> _audioChoices = {};
  final Map<String, ObsCaptureCardAudioChoice> _cardAudioChoices = {};
  ObsCaptureCardAudioChoice? _selectedCardAudio;
  bool _cardGameEnabled = false, _cardAudioWarned = false;
  Future<ObsCaptureCardAudioState> _cardAudioState() async {
    final selected = _selected;
    if (selected?.kind != WindowsSourceKind.captureCard)
      return const ObsCaptureCardAudioState(
        checked: false,
        configured: false,
        customInput: false,
      );
    return _sources!.cardAudioState(
      selected!,
      nativeStateFile: managed.captureCardStateFile,
    );
  }

  Future<ObsCaptureCardAudioState> _waitCardAudio() async {
    var state = await _cardAudioState();
    for (var attempt = 0; attempt < 15 && !state.configured; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      state = await _cardAudioState();
    }
    return state;
  }

  WindowsRecordingEngine(
    this.managed, {
    Directory? recordingDirectory,
    Directory? journalDirectory,
  }) : _recordingDirectory = recordingDirectory,
       journalDirectory =
           journalDirectory ??
           Directory('${managed.rootDirectory}/../engine-journals');
  ObsClient get broadcastClient {
    final client = _client;
    if (client == null || !client.connected)
      throw StateError('Connect the recording engine first.');
    return client;
  }

  @override
  bool get supportsStreaming => true;
  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  Future<void> connect() async {
    _client ??= await managed.launch();
    _subscription ??= _client!.events.listen((event) {
      if (event.type == 'Disconnected') {
        _preview?.stop();
        _preview?.discardPendingFrames();
        _selected = null;
        _selectedCardAudio = null;
        _cardGameEnabled = false;
        _events.add(const EngineEvent('engineConnectionLost'));
      } else if (event.type == 'Connected' &&
          _sources != null &&
          _mixer != null &&
          _stateRecovery == null) {
        _stateRecovery = _recoverRuntimeConfiguration()
            .then((_) {
              _events.add(
                EngineEvent('engineStateRecovered', {
                  'recording': _client!.state?.recording == true,
                  'streaming': _client!.state?.streaming == true,
                }),
              );
            })
            .catchError((Object _) {
              _selected = null;
              _events.add(
                const EngineEvent('warning', {
                  'message':
                      'The recording engine reconnected, but its equipment could not be confirmed. Reconnect before starting another recording.',
                }),
              );
            })
            .whenComplete(() => _stateRecovery = null);
      }
      _events.add(EngineEvent(event.type, event.data));
    });
    await _client!.connect();
    _sources ??= ObsSourceManager(_client!);
    if (_files == null) {
      final configured =
          (await _client!.request('GetRecordDirectory'))['recordDirectory']
              as String;
      final actual = await _client!.refreshState();
      final outputActive = actual.recording || actual.streaming;
      final destination = outputActive
          ? Directory(configured)
          : _recordingDirectory ?? Directory(configured);
      // Configure only an idle managed engine; never redirect an active output.
      if (_recordingDirectory != null && !outputActive) {
        await destination.create(recursive: true);
        await _client!.request('SetRecordDirectory', {
          'recordDirectory': destination.absolute.path,
        });
      }
      _files = ObsRecordingFiles(
        _client!,
        recordingDirectory: destination,
        journalDirectory: journalDirectory,
        nativePolicyFile: managed.segmentPolicyFile,
        onError: (error) {
          _events.add(EngineEvent('warning', {'message': error.toString()}));
        },
      );
      _fileSubscription = _files!.closedFiles.listen((file) {
        _unacknowledgedFiles[file.path] = file;
        _events.add(EngineEvent('closedFile', file.toJson()));
      });
      _finalizedSubscription = _files!.finalizedRecordings.listen(
        (item) => _events.add(
          EngineEvent('recordingFinalized', {
            ...item.toJson(),
            'endUTC': item.observedEndUtc.toIso8601String(),
          }),
        ),
      );
      await _files!.start();
    }
    _segments ??= ObsSegmentController(
      _client!,
      nativePolicyFile: managed.segmentPolicyFile,
      onError: (error) {
        _events.add(EngineEvent('warning', {'message': error.toString()}));
      },
    );
    await _segments!.start();
    _mixer ??= ObsAudioMixer(
      _client!,
      onError: (e) =>
          _events.add(EngineEvent('warning', {'message': e.toString()})),
    );
    _metersSubscription ??= _mixer!.meters.listen(
      (values) => _events.add(
        EngineEvent('audioMeters', {
          'levels': values.map((v) => v.toJson()).toList(),
        }),
      ),
    );
    if (_stateRecovery != null) await _stateRecovery;
    await _recoverRuntimeConfiguration();
    _safety ??= ObsRecordingSafety(
      _client!,
      minimumReserveBytes: 3000000000,
      directory:
          recordingDirectory ??
          Directory(
            (await _client!.request('GetRecordDirectory'))['recordDirectory']
                as String,
          ),
      onError: (e) =>
          _events.add(EngineEvent('warning', {'message': e.toString()})),
    );
    _healthSubscription ??= _safety!.states.listen(
      (value) => _events.add(EngineEvent('captureHealth', value.toJson())),
    );
    await _safety!.start();
    _preview ??= ObsSourcePreview(
      _client!,
      onError: (e) => _events.add(
        EngineEvent('warning', {
          'message': 'Preview is temporarily unavailable.',
        }),
      ),
    );
    _previewSubscription ??= _preview!.frames.listen(
      (bytes) => _events.add(EngineEvent('previewFrame', {'bytes': bytes})),
    );
    _preview!.start();
  }

  Future<void> _recoverRuntimeConfiguration() async {
    final actualOutput = await _client!.refreshState();
    if (actualOutput.recording || actualOutput.streaming) {
      // Restore supervision from the running native scene, without selecting or
      // reconfiguring any active capture source or audio input.
      _selected = await _sources!.selectedSource();
      if (_selected != null) _choices[_selected!.stableId] = _selected!;
      final video = await _client!.request('GetVideoSettings');
      final numerator = (video['fpsNumerator'] as num).toDouble();
      final denominator = (video['fpsDenominator'] as num).toDouble();
      recoveredFrameRate = denominator > 0 ? numerator / denominator : null;
      recoveredOutputFormat = CaptureFormat(
        index: -1,
        width: (video['outputWidth'] as num).toInt(),
        height: (video['outputHeight'] as num).toInt(),
        frameRates: [if (recoveredFrameRate != null) recoveredFrameRate!],
      );
      final card = _selected?.kind == WindowsSourceKind.captureCard;
      final cardState = card ? await _cardAudioState() : null;
      if (cardState?.configured == true) {
        final choices = await _sources!.cardAudioChoices(
          _selected!,
          nativeStateFile: managed.captureCardStateFile,
        );
        final current =
            (await _client!.request('GetInputSettings', {
                  'inputName': 'recording-workspace-captureCard',
                }))['inputSettings']
                as Map;
        _selectedCardAudio = choices
            .where(
              (c) => cardState!.customInput
                  ? !c.embedded && c.value == current['audio_device_id']
                  : c.embedded,
            )
            .firstOrNull;
      }
      final audio = await _mixer!.recoverConfiguredSources(
        confirmedExternalGameplaySource: cardState?.configured == true
            ? 'recording-workspace-captureCard'
            : null,
      );
      for (final source in audio) {
        if (source.choice != null)
          _audioChoices[source.choice!.id] = source.choice!;
        if (source.external) _cardGameEnabled = !source.muted;
      }
      _events.add(
        EngineEvent('audioRecovered', {
          'sources': [
            for (final source in audio)
              {
                ...source.toJson(),
                'name':
                    source.choice?.name ??
                    _selectedCardAudio?.name ??
                    'Capture device audio',
              },
          ],
        }),
      );
    }
  }

  /// Call only after closed media was durably ingested, validated and indexed.
  /// If the app exits earlier the observer deliberately redelivers on restart.
  Future<void> acknowledgeClosedFile(String path) async {
    final file = _unacknowledgedFiles[path];
    if (file == null) return;
    await _files!.acknowledge(file);
    _unacknowledgedFiles.remove(path);
  }

  @override
  Future<List<CaptureSource>> sources({bool includeTestCameras = false}) async {
    final result = <CaptureSource>[];
    _choices.clear();
    _cardModes.clear();
    for (final kind in [
      WindowsSourceKind.game,
      WindowsSourceKind.window,
      WindowsSourceKind.display,
      WindowsSourceKind.captureCard,
    ]) {
      try {
        for (final choice in await _sources!.discover(kind)) {
          _choices[choice.stableId] = choice;
          result.add(
            CaptureSource(
              id: choice.stableId,
              name: choice.label,
              kind: switch (kind) {
                WindowsSourceKind.game => SourceKind.game,
                WindowsSourceKind.window => SourceKind.window,
                WindowsSourceKind.display => SourceKind.display,
                _ => SourceKind.captureCard,
              },
            ),
          );
        }
      } on ObsException catch (error) {
        _events.add(EngineEvent('warning', {'message': error.message}));
      }
    }
    return result;
  }

  Future<CaptureSource> sourceDetails(CaptureSource source) async {
    _preview?.discardPendingFrames();
    try {
      final choice = _choices[source.id];
      if (choice == null)
        throw StateError('This video source is unavailable. Choose it again.');
      if (choice.kind != WindowsSourceKind.captureCard) return source;
      final modes = await _sources!.cardFormats(choice);
      _cardModes[source.id] = modes;
      return CaptureSource(
        id: source.id,
        name: source.name,
        kind: source.kind,
        formats: [
          for (final mode in modes)
            CaptureFormat(
              index: mode.index,
              width: mode.width,
              height: mode.height,
              frameRates: [mode.fps],
              stableId: mode.id,
            ),
        ],
      );
    } finally {
      _preview?.discardPendingFrames();
    }
  }

  Future<void> setSegmentDuration(Duration duration) async {
    if (_segments == null)
      throw StateError('Connect the recording engine first.');
    await _segments!.configure(
      duration: duration,
      nativePolicyFile: managed.segmentPolicyFile,
    );
  }

  Future<void> changeRecordingDirectory(Directory directory) async {
    if (_files == null || _safety == null)
      throw StateError('Connect the recording engine first.');
    final previous = _files!.recordingDirectory;
    await _files!.changeRecordingDirectory(directory);
    try {
      await _safety!.changeRecordingDirectory(_files!.recordingDirectory);
    } catch (_) {
      await _files!.changeRecordingDirectory(previous);
      rethrow;
    }
    _recordingDirectory = _files!.recordingDirectory;
  }

  Future<List<Map<String, dynamic>>> audioChoices(String slot) async {
    final selected = _selected;
    if (slot == 'game' && selected?.kind == WindowsSourceKind.captureCard) {
      await _waitCardAudio();
      final choices = await _sources!.cardAudioChoices(
        selected!,
        nativeStateFile: managed.captureCardStateFile,
      );
      _cardAudioChoices.clear();
      return [
        for (final choice in choices)
          (() {
            final id = 'cardAudio:${selected.stableId}:${choice.id}';
            _cardAudioChoices[id] = choice;
            return <String, dynamic>{
              'slot': 'game',
              'id': id,
              'name': choice.name,
              'videoSourceId': selected.stableId,
            };
          })(),
      ];
    }
    final choices = await _mixer!.choices(ObsAudioSlot.values.byName(slot));
    for (final choice in choices) {
      _audioChoices[choice.id] = choice;
    }
    return choices.map((c) => c.toJson()).toList();
  }

  Future<void> restoreMutedAudio(String id) async {
    final choice = _audioChoices[id];
    if (choice == null) throw StateError('This audio source is unavailable.');
    await _mixer!.select(choice, muted: true);
  }

  Future<void> chooseAudio(String id) async {
    final card = _cardAudioChoices[id];
    if (card != null && _selected?.kind == WindowsSourceKind.captureCard) {
      await _sources!.selectCardAudio(_selected!, card);
      if (!(await _waitCardAudio()).configured) {
        throw StateError(
          'This capture audio input is not ready. Check its connection and choose it again.',
        );
      }
      await _mixer!.setExternalGameplayAudio(true);
      _selectedCardAudio = card;
      _cardGameEnabled = true;
      _cardAudioWarned = false;
      return;
    }
    final choice = _audioChoices[id];
    if (choice == null) throw StateError('This audio source is unavailable.');
    await _mixer!.select(choice);
  }

  Future<void> setAudioEnabled(String slot, bool value) async {
    if (slot == 'game' &&
        _selectedCardAudio != null &&
        value &&
        !(await _cardAudioState()).configured) {
      throw StateError(
        'Your selected capture audio input is unavailable. Choose it again or keep it off.',
      );
    }
    await _mixer!.enabled(ObsAudioSlot.values.byName(slot), value);
    if (slot == 'game' && _selectedCardAudio != null) _cardGameEnabled = value;
  }

  Future<void> processAudio({
    bool duck = false,
    bool noiseSuppression = false,
    double microphoneGainDb = -3,
    double voiceGainDb = -3,
    double gameGainDb = -9,
  }) => _mixer!.applyProcessing(
    ObsAudioProcessing(
      duckGame: duck,
      noiseSuppression: noiseSuppression,
      microphoneGainDb: microphoneGainDb,
      voiceGainDb: voiceGainDb,
      gameGainDb: gameGainDb,
    ),
  );
  Future<void> forgetAudio(String slot) =>
      _mixer!.forget(ObsAudioSlot.values.byName(slot));
  Future<List<String>> qualityChoices() async => (await ObsQualityController(
    _client!,
  ).available()).map((v) => v.name).toList();
  Future<Map<String, dynamic>> setQuality(String quality) async {
    final previousAudio = _selectedCardAudio;
    final previousAudioEnabled = _cardGameEnabled;
    final applied = await ObsQualityController(
      _client!,
    ).apply(ObsQuality.values.byName(quality));
    if (_files != null)
      await _client!.request('SetRecordDirectory', {
        'recordDirectory': _files!.recordingDirectory.absolute.path,
      });
    if (_segments != null)
      await _segments!.configure(
        duration: _segments!.duration,
        nativePolicyFile: managed.segmentPolicyFile,
      );
    await _mixer!.syncTrackMask();
    final selected = _selected;
    if (selected?.kind == WindowsSourceKind.captureCard) {
      final modes = _cardModes[selected!.stableId];
      final previous = _selectedCardMode;
      if (modes != null && previous != null) {
        await selectSource(
          CaptureSource(
            id: selected.stableId,
            name: selected.label,
            kind: SourceKind.captureCard,
          ),
          format: CaptureFormat(
            index: previous.index,
            width: previous.width,
            height: previous.height,
            frameRates: [previous.fps],
            stableId: previous.id,
          ),
          fps: previous.fps,
        );
      }
    }
    if (previousAudio != null &&
        _selected?.kind == WindowsSourceKind.captureCard) {
      await _sources!.selectCardAudio(_selected!, previousAudio);
      if (!(await _waitCardAudio()).configured)
        throw StateError(
          'Your capture audio input needs to be selected again.',
        );
      await _mixer!.setExternalGameplayAudio(true);
      await _mixer!.enabled(ObsAudioSlot.game, previousAudioEnabled);
      _selectedCardAudio = previousAudio;
      _cardGameEnabled = previousAudioEnabled;
      _events.add(
        EngineEvent('audioSelected', {
          'slot': 'game',
          'id': 'cardAudio:${_selected!.stableId}:${previousAudio.id}',
          'name': previousAudio.name,
          'enabled': previousAudioEnabled,
          'videoSourceId': _selected!.stableId,
        }),
      );
    }
    final video = await _client!.request('GetVideoSettings');
    return {
      ...applied.toJson(),
      'width': video['outputWidth'],
      'height': video['outputHeight'],
      'fpsNumerator': video['fpsNumerator'],
      'fpsDenominator': video['fpsDenominator'],
    };
  }

  Future<void> applyOverlay(
    String kind,
    String content, {
    required bool includeInRecording,
    double x = 0.03,
    double y = 0.03,
    double width = 0.35,
    double height = 0.18,
  }) async {
    final video = await _client!.request('GetVideoSettings');
    final canvasWidth = (video['baseWidth'] as num).toDouble();
    final canvasHeight = (video['baseHeight'] as num).toDouble();
    await composition.apply(
      ObsOverlay(
        id: 'workspace-overlay',
        kind: ObsOverlayKind.values.byName(kind),
        content: content,
        x: x * canvasWidth,
        y: y * canvasHeight,
        width: width * canvasWidth,
        height: height * canvasHeight,
      ),
      includeInRecording: includeInRecording,
    );
  }

  Future<void> removeOverlay() => composition.remove('workspace-overlay');

  Future<void> setOverlayLayers(List<Map<String, Object?>> layers) async {
    final video = await _client!.request('GetVideoSettings');
    final width = (video['baseWidth'] as num).toDouble();
    final height = (video['baseHeight'] as num).toDouble();
    await composition.setLayers([
      for (var i = 0; i < layers.length; i++)
        ObsOverlayLayer(
          ObsOverlay(
            id: layers[i]['id'] as String,
            kind: ObsOverlayKind.values.byName(
              {'chat', 'counter'}.contains(layers[i]['kind'])
                  ? 'text'
                  : layers[i]['kind'] as String,
            ),
            content: (layers[i]['content'] as String?)?.isNotEmpty == true
                ? layers[i]['content'] as String
                : 'Connecting…',
            x: (layers[i]['x'] as num).toDouble() * width,
            y: (layers[i]['y'] as num).toDouble() * height,
            width: (layers[i]['width'] as num).toDouble() * width,
            height: (layers[i]['height'] as num).toDouble() * height,
          ),
          includeInRecording: layers[i]['includeInRecording'] == true,
          visible: layers[i]['visible'] != false,
          order: i,
        ),
    ]);
  }

  Future<void> updateOverlayText(String id, String text) =>
      composition.updateText(id, text);
  Future<bool> closeIfIdle() => managed.closeIfIdle(_client!);
  Future<void> acknowledgeFinalized(String id) =>
      _files!.acknowledgeFinalized(id);
  @override
  Future<List<CaptureAudioInput>> audioInputs() async => [
    for (final choice in await audioChoices('microphone'))
      CaptureAudioInput(
        id: choice['id'] as String,
        name: choice['name'] as String,
        external: false,
      ),
  ];
  @override
  Future<void> selectAudioInput(CaptureAudioInput input) async {
    await audioInputs();
    await chooseAudio(input.id);
  }

  Future<void> disableMicrophone() => forgetAudio('microphone');

  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {
    _preview?.discardPendingFrames();
    try {
      final choice = _choices[source.id];
      if (choice == null)
        throw StateError(
          'The selected source is unavailable. Choose a replacement.',
        );
      if (_selected?.stableId != choice.stableId)
        await _mixer!.forget(ObsAudioSlot.game);
      ObsCaptureCardFormat? cardMode;
      if (choice.kind == WindowsSourceKind.captureCard) {
        cardMode = _cardModes[source.id]
            ?.where(
              (m) =>
                  m.index == format?.index &&
                  m.width == format?.width &&
                  m.height == format?.height &&
                  fps != null &&
                  (m.fps - fps).abs() < 0.001 &&
                  (format?.stableId == null || m.id == format!.stableId),
            )
            .firstOrNull;
        if (cardMode == null)
          throw StateError(
            'Choose a supported capture format for this device.',
          );
      }
      final previousVideo = cardMode == null
          ? null
          : await _client!.request('GetVideoSettings');
      try {
        if (cardMode != null) {
          await _client!.request('SetVideoSettings', {
            'baseWidth': cardMode.width,
            'baseHeight': cardMode.height,
            'outputWidth': cardMode.width,
            'outputHeight': cardMode.height,
            'fpsNumerator': 10000000,
            'fpsDenominator': cardMode.frameInterval100ns,
          });
        }
        await _sources!.select(choice, cardFormat: cardMode);
      } catch (_) {
        if (previousVideo != null)
          await _client!.request('SetVideoSettings', {
            for (final key in [
              'baseWidth',
              'baseHeight',
              'outputWidth',
              'outputHeight',
              'fpsNumerator',
              'fpsDenominator',
            ])
              key: previousVideo[key],
          });
        rethrow;
      }
      _selected = choice;
      _sourceUnavailable = false;
      _selectedCardMode = cardMode;
      await _mixer!.setExternalGameplayAudio(false);
      _selectedCardAudio = null;
      _cardGameEnabled = false;
      _cardAudioChoices.clear();
      _events.add(const EngineEvent('audioCleared', {'slot': 'game'}));
      if ({
        WindowsSourceKind.game,
        WindowsSourceKind.window,
      }.contains(choice.kind)) {
        final audio = await _mixer!.choices(ObsAudioSlot.game);
        final matching = audio.where((a) => a.value == choice.value).toList();
        if (matching.length == 1) {
          await _mixer!.select(matching.single);
          _events.add(
            EngineEvent('audioSelected', {
              ...matching.single.toJson(),
              'videoSourceId': source.id,
            }),
          );
        }
      }
    } finally {
      _preview?.discardPendingFrames();
    }
  }

  @override
  Future<EngineSnapshot> snapshot() async {
    await _stateRecovery;
    await _mixer?.checkSources();
    if (_selectedCardAudio != null && _cardGameEnabled) {
      final audio = await _cardAudioState();
      if (audio.checked && !audio.configured && !_cardAudioWarned) {
        _cardAudioWarned = true;
        _cardGameEnabled = false;
        await _mixer!.enabled(ObsAudioSlot.game, false);
        _events.add(
          const EngineEvent('audioUnavailable', {
            'slot': 'game',
            'message':
                'Your capture audio input disconnected. Choose it again before enabling it.',
          }),
        );
      }
    }
    var state = await _client!.refreshState();
    if ((state.recording || state.streaming) &&
        !_sourceUnavailable &&
        _selected != null &&
        !await _sources!.available(_selected!)) {
      await _sources!.disable(_selected!.kind);
      if (state.recording) await _client!.stopRecording();
      _sourceUnavailable = true;
      _events.add(
        EngineEvent('sourceUnavailable', {
          'sourceId': _selected!.stableId,
          'message':
              'Your selected source disconnected or closed. Saved footage has been kept. Choose a source to continue.',
        }),
      );
      state = await _client!.refreshState();
    }
    return EngineSnapshot(
      connected: _client!.connected,
      recording: state.recording,
      streaming: state.streaming,
      duration: Duration(milliseconds: state.recordingMilliseconds),
    );
  }

  @override
  Future<void> start(String recordingId) async {
    if (_selected == null || !await _sources!.available(_selected!)) {
      throw StateError(
        'Your selected source is unavailable. Choose it before recording.',
      );
    }
    await _mixer!.checkSources();
    await _mixer!.validateEnabledSources();
    if (_selectedCardAudio != null &&
        _cardGameEnabled &&
        !(await _cardAudioState()).configured) {
      throw StateError(
        'Your selected capture audio input is unavailable. Choose it again or turn it off.',
      );
    }
    await _mixer!.syncTrackMask();
    await _safety!.ensureCapacity();
    await _sources!.silenceDefaultAudio();
    await _segments!.ensureNativeReady();
    await _files!.begin(recordingId);
    await _client!.startRecording();
    final obs = _client!.state;
    if (obs != null && obs.recording) {
      _events.add(
        EngineEvent('obsVoiceClock', {
          'recordingId': recordingId,
          'startUTC': (obs.recordingSampleUtc ?? DateTime.now().toUtc())
              .subtract(Duration(milliseconds: obs.recordingMilliseconds))
              .toIso8601String(),
        }),
      );
    }
  }

  @override
  Future<void> stop() async {
    await _client!.stopRecording();
  }

  Future<void> startStream() => _client!.startStreaming();
  Future<void> stopStream() => _client!.stopStreaming();
  @override
  Future<void> dispose() async {
    await _metersSubscription?.cancel();
    await _healthSubscription?.cancel();
    await _previewSubscription?.cancel();
    await _finalizedSubscription?.cancel();
    await _mixer?.dispose();
    await _safety?.dispose();
    await _preview?.dispose();
    _composition?.dispose();
    await _segments?.stop();
    await _subscription?.cancel();
    await _files?.dispose();
    await _fileSubscription?.cancel();
    await _client?.dispose();
    await _events.close();
  }
}

class UnsupportedRecordingEngine implements RecordingEngine {
  @override
  Stream<EngineEvent> get events => const Stream.empty();
  @override
  bool get supportsStreaming => false;
  @override
  Future<void> connect() async => throw UnsupportedError(
    'Recording is supported on Windows 11 and iPadOS. This host can run automated checks only.',
  );
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async => throw UnsupportedError(
    'No recording engine for ${Platform.operatingSystem}.',
  );
  @override
  Future<EngineSnapshot> snapshot() async => const EngineSnapshot();
  @override
  Future<void> start(String id) async =>
      throw UnsupportedError('Recording unavailable.');
  @override
  Future<void> stop() async => throw UnsupportedError('Recording unavailable.');
  @override
  Future<void> dispose() async {}
}
