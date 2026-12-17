import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'obs_client.dart';

class ManagedObs {
  // Process-scoped for these exact bundled files only. Never change the user's
  // persistent policy; enforced enterprise policy can still reject execution.
  static const _powerShellStartup = <String>[
    '-NoLogo',
    '-NoProfile',
    '-NonInteractive',
    '-WindowStyle',
    'Hidden',
    '-ExecutionPolicy',
    'Bypass',
  ];
  static const version = '33.0.3';
  static const archiveSha256 =
      '18a68c325adbda6f6082d5281021a8d1e35a6432842800618e8690b71925c107';
  File get captureCardStateFile =>
      File('${segmentPolicyFile.path}.capture-card.json');
  File get segmentPolicyFile =>
      File(p.join(rootDirectory, 'segment-policy.json'));
  final String rootDirectory;
  final String launcherScript;
  ManagedObs({required this.rootDirectory, required this.launcherScript});

  /// Download and configure the pinned engine, then request the one-time Windows
  /// UAC firewall step. Call from explicit onboarding; cancellation is an error.
  Future<void> prepare({
    required String recordingDirectory,
    String? firewallScript,
    void Function(String step)? onStep,
  }) async {
    if (!Platform.isWindows)
      throw UnsupportedError('Managed OBS requires Windows 11.');
    final setup = File(p.absolute(launcherScript));
    final firewall = File(
      p.absolute(
        firewallScript ??
            p.join(p.dirname(launcherScript), 'windows-firewall.ps1'),
      ),
    );
    if (!await setup.exists() || !await firewall.exists()) {
      throw const ObsException(
        'Recording engine setup files are missing. Reinstall the application.',
      );
    }
    onStep?.call('Preparing the recording engine');
    final install = await Process.run('powershell.exe', [
      ..._powerShellStartup,
      '-File',
      setup.path,
      '-Root',
      p.absolute(rootDirectory),
      '-Action',
      'Install',
      '-RecordingDirectory',
      p.absolute(recordingDirectory),
    ], runInShell: false);
    if (install.exitCode != 0) {
      throw const ObsException(
        'The recording engine could not be prepared. Check your connection and try again.',
      );
    }
    onStep?.call(
      'Securing local engine control — Windows may ask for administrator approval',
    );
    final secure = await Process.run('powershell.exe', [
      ..._powerShellStartup,
      '-File',
      firewall.path,
      '-Root',
      p.absolute(rootDirectory),
    ], runInShell: false);
    if (secure.exitCode != 0) {
      throw const ObsException(
        'Windows could not secure the recording engine. Approve the one-time firewall setup to continue.',
      );
    }
  }

  /// Graceful shutdown is permitted only after fresh authenticated idle checks.
  /// WM_CLOSE reaches OBS's actual closeEvent, which saves configuration and exits
  /// even while hidden in the tray; active-output confirmation is left enabled.
  /// No force kill is used. A timeout/refusal leaves the process intact.
  Future<bool> closeIfIdle(ObsClient client) async {
    if (!Platform.isWindows)
      throw UnsupportedError('Managed OBS requires Windows.');
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming) return false;
    final again = await client.refreshState();
    if (again.recording || again.streaming) return false;
    client.suspendAutomaticReconnect();
    var closed = false;
    try {
      final result = await _runControlAction('CloseIdle');
      if (result.exitCode != 0) return false;
      final output = result.stdout;
      if (output is! String) throw _invalidControlResponse;
      final response = _parseControlResponse(output);
      if (response.length != 1 || response['closed'] is! bool)
        throw _invalidControlResponse;
      closed = response['closed'] == true;
      return closed;
    } finally {
      if (!closed) client.resumeAutomaticReconnect();
    }
  }

  static const _invalidControlResponse = ObsException(
    'The recording engine returned an invalid local control response. Reopen the application or check engine installation.',
  );

  Future<ProcessResult> _runControlAction(String action) async {
    try {
      return await Process.run('powershell.exe', [
        ..._powerShellStartup,
        '-File',
        p.absolute(launcherScript),
        '-Root',
        p.absolute(rootDirectory),
        '-Action',
        action,
      ], runInShell: false);
    } catch (_) {
      // Process stdout/stderr decoding can fail before JSON parsing; those
      // exceptions must not expose source bytes or launcher credentials either.
      throw _invalidControlResponse;
    }
  }

  static Map<String, dynamic> _parseControlResponse(String output) {
    try {
      // Bound before decoding: parser exceptions must never retain/echo launcher
      // stdout, which contains the private WebSocket password.
      if (output.isEmpty ||
          output.length > 8192 ||
          utf8.encode(output).length > 16384)
        throw _invalidControlResponse;
      final text = output.startsWith('\uFEFF') ? output.substring(1) : output;
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) throw _invalidControlResponse;
      return decoded;
    } catch (_) {
      throw _invalidControlResponse;
    }
  }

  /// Parses only the pinned launcher's local port/password envelope. Never logs
  /// stdout, includes it in an exception, exposes a credential value object, or
  /// accepts a remote endpoint. Constructing a client does not connect to OBS.
  static ObsClient parseLaunchResponse(String output) {
    try {
      final connection = _parseControlResponse(output);
      final port = connection['port'];
      final password = connection['password'];
      if (connection.length != 2 ||
          !connection.containsKey('port') ||
          !connection.containsKey('password') ||
          port is! int ||
          port < 1024 ||
          port > 65535 ||
          password is! String ||
          password.length < 16 ||
          password.length > 512 ||
          password.trim() != password ||
          password.codeUnits.any((c) => c < 32 || c == 127))
        throw _invalidControlResponse;
      return ObsClient(
        endpoint: Uri(scheme: 'ws', host: '127.0.0.1', port: port),
        password: password,
        expectedObsVersion: version,
        initialConnectionTimeout: const Duration(seconds: 45),
      );
    } catch (_) {
      throw _invalidControlResponse;
    }
  }

  // This is only a fast first-run check. The launcher still verifies ownership,
  // firewall isolation and the pinned installation before connecting.
  Future<void> requireInstallation() async {
    final executable = File(
      p.join(rootDirectory, 'obs-$version', 'bin', '64bit', 'obs64.exe'),
    );
    if (!await executable.exists()) {
      throw const ObsException(
        'Select Prepare equipment to set up recording on this PC.',
      );
    }
  }

  /// The signed/distributed script provisions a protected portable configuration,
  /// verifies firewall isolation, and launches OBS without placing secrets in argv.
  /// Launching never terminates an already running managed engine.
  Future<ObsClient> launch() async {
    if (!Platform.isWindows)
      throw UnsupportedError('Managed OBS requires Windows 11.');
    final script = File(launcherScript);
    if (!await script.exists())
      throw const ObsException(
        'Recording engine launcher is missing. Reinstall the application.',
      );
    await requireInstallation();
    final result = await _runControlAction('Launch');
    if (result.exitCode != 0) {
      // Script stderr is diagnostic-only: never include process output in UI logs.
      throw const ObsException(
        'The managed recording engine could not start. Check installation and firewall setup.',
      );
    }
    final output = result.stdout;
    if (output is! String) throw _invalidControlResponse;
    final client = parseLaunchResponse(output);
    // Restart only the owned managed process if absent, then recover actual
    // output state. Never replay a recording/streaming start after engine crash.
    client.reconnectFactory = launch;
    return client;
  }
}
