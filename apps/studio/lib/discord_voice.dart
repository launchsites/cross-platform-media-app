import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'application_secrets.dart';
import 'discord_call.dart';
import 'voice_engine.dart';
import 'voice_meter.dart';
import 'voice_recovery.dart';

final voiceTrial =
    const bool.fromEnvironment('STUDIO_VOICE_TRIAL') ||
    (Platform.isWindows && const NativeVoiceEngine().supported);

class VoiceController extends ChangeNotifier {
  VoiceController({
    this.retryDelay = const Duration(seconds: 5),
    this.engine = const NativeVoiceEngine(),
    this.makeCall = DiscordCall.new,
    this.vaultFactory,
    this.documents = getApplicationDocumentsDirectory,
    this.apiFactory = DiscordApi.new,
  });
  final Duration retryDelay;
  final VoiceEngine engine;
  Timer? _retry;
  int _attempt = 0, _generation = 0;
  bool _joinAfterScan = false;
  Directory? _root, _take;
  int _lead = 0;
  VoiceRoom? _previous;
  Future<void> _logTail = Future.value();
  void _trace(String event) {
    if (engine is! NativeVoiceEngine) return;
    final line =
        '${DateTime.now().toUtc().toIso8601String()} ${_positionUs ~/ 1000}ms $event';
    _logTail = _logTail.then((_) async {
      try {
        final f = File(
          '${(await getApplicationSupportDirectory()).path}/voice-events.log',
        );
        final lines = await f.exists() && await f.length() < 32768
            ? await f.readAsLines()
            : <String>[];
        if (lines.length >= 160) lines.removeRange(0, lines.length - 159);
        await f.writeAsString([...lines, line, ''].join('\n'));
      } catch (_) {}
    });
  }

  void _remember(DiscordCall call) {
    if (call.choices.isEmpty) return;
    calls = Map.of(call.choices);
    if (!calls.containsKey(selectedCall)) selectedCall = null;
  }

  final Future<ApplicationSecrets> Function()? vaultFactory;
  final Future<Directory> Function() documents;
  final DiscordApi Function(String) apiFactory;
  final DiscordCall Function(DiscordApi, void Function(String)) makeCall;
  static const _key = 'discord.personal.bot';
  ApplicationSecrets? _vault;
  String? _token;
  String? invite;
  Map<String, String> calls = {};
  String? selectedCall;
  void selectCall(String? id) {
    if (active || busy || saving || (id != null && !calls.containsKey(id))) {
      return;
    }
    _retry?.cancel();
    selectedCall = id;
    notifyListeners();
  }

  Future<void> findCalls() async {
    if (!connected || active || busy || saving) return;
    busy = true;
    status = 'Looking for your call…';
    notifyListeners();
    final probe = makeCall(apiFactory(_token!), (_) {})..discoverOnly = true;
    try {
      await probe.join().timeout(const Duration(seconds: 30));
      calls = Map.of(probe.choices);
      if (!calls.containsKey(selectedCall)) selectedCall = null;
      status = probe.onlyCall != null
          ? 'Found ${probe.onlyCall}. Recording starts with your game.'
          : 'Choose your call.';
    } catch (e) {
      _remember(probe);
      _trace('scan failed');
      status = e is VoiceFailure
          ? e.message
          : 'Couldn’t check Discord. Try again.';
    } finally {
      probe.close();
      busy = false;
      if (_joinAfterScan && _playing && enabled) unawaited(begin(game: true));
      _joinAfterScan = false;
      notifyListeners();
    }
  }

  String status = 'Use a personal bot to record your current call.';
  String? folder;
  bool enabled = false, busy = false, saving = false, withGame = false;
  DiscordCall? _call;
  Timer? _timer;
  bool _native = false;
  VoiceLevels? get meter {
    final source = engine;
    if (!_native || !active || source is! VoiceLevels) return null;
    if (source is NativeVoiceEngine && !source.hasMeter) return null;
    return source as VoiceLevels;
  }

  bool get active => _call != null;
  bool get canRetry =>
      _playing && enabled && connected && !active && !saving && !busy;
  bool get connected => _token != null;
  bool get available => engine.supported;
  Future<void>? _load;
  Future<void> load() => _load ??= _restore();
  Future<void> _restore() async {
    if (!available) {
      status = 'Discord voice is unavailable in this build.';
      notifyListeners();
      return;
    }
    try {
      _vault =
          await vaultFactory?.call() ??
          ApplicationSecrets(await getApplicationSupportDirectory());
      _token = await _vault!.read(_key);
      if (connected) {
        status = 'Join voice on your phone. Studio follows your call.';
      }
    } catch (_) {
      status = 'Couldn’t open secure storage.';
    }
    notifyListeners();
  }

  Future<void> connect(String token) async {
    if (busy || active || saving || token.isEmpty) return;
    busy = true;
    notifyListeners();
    try {
      await load();
      if (_vault == null) {
        throw const VoiceFailure('Secure storage unavailable.');
      }
      final app = await apiFactory(token).identity();
      await _vault!.write(_key, token);
      _token = token;
      calls = {};
      selectedCall = null;
      invite = Uri.https('discord.com', '/oauth2/authorize', {
        'client_id': app.id,
        'scope': 'bot',
        'permissions': '1051648',
      }).toString();
      status = 'Add the bot to your server, then join voice on your phone.';
    } on VoiceFailure catch (e) {
      status = e.message;
    } catch (_) {
      status = 'Couldn’t connect the bot. Check Discord and try again.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> forget() async {
    if (active || busy || saving) return;
    await load();
    try {
      await _vault?.delete(_key);
      _token = null;
      calls = {};
      selectedCall = null;
      invite = null;
      enabled = false;
      status = 'Bot disconnected.';
    } catch (_) {
      status = 'Couldn’t remove the saved bot.';
    }
    notifyListeners();
  }

  bool _playing = false;
  final _clock = Stopwatch();
  String? _gameId;
  bool _anchored = false;
  int _offsetUs = 0;
  int get _positionUs =>
      (_clock.elapsedMicroseconds + _offsetUs).clamp(0, 1 << 52);

  void prepareGame(String id) {
    _root = null;
    _previous = null;
    _attempt = 0;
    _gameId = id;
    _anchored = false;
    _clock
      ..stop()
      ..reset();
    _offsetUs = 0;
  }

  void captureStarted(String id, DateTime start) {
    // OBS sends its start event asynchronously, often just after start() returns.
    if (id != _gameId || _anchored || _native) return;
    _anchored = true;
    _clock.reset();
    _offsetUs = DateTime.now().toUtc().difference(start).inMicroseconds;
    _clock.start();
  }

  void include(bool on) {
    enabled = on;
    if (!on) {
      unawaited(end());
    } else if (_playing) {
      unawaited(begin(game: true));
    } else if (!active) {
      unawaited(findCalls());
    }
    notifyListeners();
  }

  Future<void> begin({bool game = false, VoiceRoom? resume}) async {
    if (_playing && enabled) game = true;
    if ((busy || saving) && game && _playing && enabled) _joinAfterScan = true;
    if (active || busy || saving || !connected || !available) return;
    _retry?.cancel();
    if (resume == null) _attempt = 0;
    _take = null;
    _trace(resume == null ? 'join' : 'retry $_attempt');
    late final DiscordCall call;
    call = makeCall(apiFactory(_token!), (reason) {
      if (_call != call) return;
      _trace('gateway ${call.lastEvent}');
      unawaited(
        _finish(reason, retry: call.transient ? resume ?? call.room : null),
      );
    });
    call.preferredChannel = resume?.channel ?? selectedCall;
    call.reconnectRoom = resume;
    _call = call;
    withGame = game;
    status = 'Joining your Discord call…';
    notifyListeners();
    try {
      final config = await call.join().timeout(const Duration(seconds: 35));
      if (_call != call) return;
      _remember(call);
      final docs = await documents();
      final parent = await Directory(
        Platform.isWindows
            ? '${docs.path}/Studio/Discord Voice'
            : '${docs.path}/Discord Voice',
      ).create(recursive: true);
      final id = _gameId;
      final prefix =
          game && id != null && RegExp(r'^[\w-]{1,128}$').hasMatch(id)
          ? 'Game-$id-'
          : 'Call-';
      final dir =
          game && _root != null && _previous?.channel == call.room?.channel
          ? await _root!.createTemp('Resume-')
          : await parent.createTemp(prefix);
      if (_call != call) return;
      folder = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
      _take = dir;
      _lead = game ? _positionUs : 0;
      _trace('native start members=${call.room?.members.length}');
      final port = Uri.tryParse('wss://${config["endpoint"]}')?.port;
      _trace('voice port ${port ?? -1}');
      _native = engine.start({...config, 'folder': dir.path, 'leadUs': _lead});
      if (!_native) throw const VoiceFailure('Couldn’t open Discord audio.');
      _timer = Timer.periodic(const Duration(milliseconds: 500), (t) {
        final state = engine.state;
        if (state <= 0) {
          _trace('native stopped $state');
          unawaited(
            _finish(switch (state) {
              -2 =>
                'The speakers in the call changed. Check who’s there before retrying.',
              -3 => 'Couldn’t write voice audio. Check free space.',
              _ => 'Discord audio disconnected.',
            }, retry: state == -1 ? call.room : null),
          );
          return;
        }
        final next = switch (state) {
          3 => 'Recording voices · ${call.room?.name}',
          2 => 'Listening for voices…',
          _ => 'Connecting audio…',
        };
        if (status != next) {
          _trace('native state $state');
          status = next;
          notifyListeners();
        }
      });
    } catch (e) {
      if (_call == call) {
        _remember(call);
        _trace('join failed ${e.runtimeType} ${call.lastEvent}');
        await _finish(
          switch (e) {
            VoiceFailure() => e.message,
            TimeoutException() =>
              'Discord took too long to connect. Check your call and try again.',
            _ => 'Discord couldn’t connect.',
          },
          retry:
              call.transient ||
                  e is TimeoutException ||
                  e is SocketException ||
                  (e is VoiceFailure &&
                      e.message == 'Your bot is already in a call.')
              ? resume ?? call.room
              : null,
        );
      }
    }
  }

  Future<void> end([String reason = '']) {
    _generation++;
    _retry?.cancel();
    _joinAfterScan = false;
    return _finish(reason);
  }

  Future<void> _finish(String reason, {VoiceRoom? retry}) async {
    final call = _call;
    if (call == null) return;
    final generation = _generation;
    final game = withGame;
    final id = _gameId;
    final take = _take;
    final root = _root;
    final stopUs = withGame ? _positionUs : 0;
    _trace(
      'stop ${retry != null
          ? "network"
          : reason.isEmpty
          ? "requested"
          : "interrupted"}',
    );
    _call = null;
    withGame = false;
    _timer?.cancel();
    call.close();
    saving = true;
    status = 'Saving voices…';
    notifyListeners();
    try {
      final result = _native ? await engine.stop(timelineUs: stopUs) : 0;
      _trace('save $result');
      if (result == 1 && take != null && game && id != null) {
        final nested = root != null && take.parent.path == root.path;
        if (nested) await joinVoiceTakes(root, take, _lead);
        if (_gameId == id && _playing) {
          _root = nested ? root : take;
          _previous = call.room;
        }
      }
      if (result < 0) retry = null;
      final saved = switch (result) {
        1 when Platform.isWindows =>
          'Saved in Documents → Studio → Discord Voice → $folder',
        1 => 'Saved in Files → Studio → Discord Voice → $folder',
        0 => 'No voices saved.',
        _ => 'Couldn’t finish the audio. Partial files kept.',
      };
      status = '$reason $saved'.trim();
    } catch (_) {
      retry = null;
      status = 'Couldn’t finish the mix. Check the voice files in Studio.';
    } finally {
      saving = false;
      _native = false;
      if (_joinAfterScan && _playing && enabled) {
        _joinAfterScan = false;
        unawaited(begin(game: true));
      }
      final expected = retry;
      if (expected != null &&
          game &&
          _playing &&
          enabled &&
          id == _gameId &&
          generation == _generation &&
          _attempt < 4) {
        final delay = retryDelay * (1 << _attempt++);
        status = 'Discord disconnected. Retrying in ${delay.inSeconds}s…';
        _retry = Timer(delay, () {
          if (_playing &&
              enabled &&
              generation == _generation &&
              id == _gameId &&
              !active &&
              !busy) {
            unawaited(begin(game: true, resume: expected));
          }
        });
      }
      notifyListeners();
    }
  }

  void gameStarted() {
    _clock.start();
    _playing = true;
    if (enabled) unawaited(begin(game: true));
  }

  void gameStopped() {
    _playing = false;
    _retry?.cancel();
    _generation++;
    _joinAfterScan = false;
    if (withGame) unawaited(end());
    _root = null;
    _previous = null;
    _gameId = null;
    _clock
      ..stop()
      ..reset();
    _offsetUs = 0;
  }
}

class VoicePanel extends StatefulWidget {
  const VoicePanel(
    this.voice, {
    super.key,
    this.settings = false,
    this.standalone = false,
  });
  final VoiceController voice;
  final bool settings, standalone;
  @override
  State<VoicePanel> createState() => _VoicePanelState();
}

class _VoicePanelState extends State<VoicePanel> {
  final input = TextEditingController();
  bool expanded = false;
  Widget _calls(VoiceController v) => Row(
    children: [
      Expanded(
        child: DropdownButton<String>(
          isExpanded: true,
          value: v.selectedCall ?? '',
          items: [
            const DropdownMenuItem(
              value: '',
              child: Text(
                'Find my call automatically',
                overflow: TextOverflow.ellipsis,
              ),
            ),
            for (final c in v.calls.entries)
              DropdownMenuItem(
                value: c.key,
                child: Text(c.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: v.busy || v.saving
              ? null
              : (id) => v.selectCall(id == '' ? null : id),
        ),
      ),
      IconButton(
        tooltip: 'Find my Discord calls',
        onPressed: v.busy || v.saving ? null : v.findCalls,
        icon: const Icon(Icons.refresh),
      ),
    ],
  );
  @override
  void initState() {
    super.initState();
    unawaited(widget.voice.load());
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> openLink(String link) async {
    try {
      if (await launchUrl(
        Uri.parse(link),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } catch (_) {}
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Couldn’t open Discord.')));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.voice,
    builder: (context, _) {
      final v = widget.voice;
      final locked = v.saving || v.busy;
      if (!widget.settings && !v.connected) return const SizedBox.shrink();
      final indicator = switch (v.meter) {
        final VoiceLevels source => VoiceMeter(source),
        null => const Icon(Icons.headset_mic_outlined),
      };
      if (!widget.settings) {
        final toggle = SwitchListTile(
          secondary: indicator,
          title: const Text('Include Discord voices'),
          subtitle: Text(
            v.enabled || v.active || v.saving
                ? v.status
                : 'Record your current call with the game',
          ),
          value: v.enabled,
          onChanged: locked
              ? null
              : (value) {
                  v.include(value);
                },
        );
        if (!v.enabled || v.active || v.saving) return toggle;
        return Column(
          children: [
            toggle,
            _calls(v),
            if (v.canRetry)
              TextButton.icon(
                onPressed: () {
                  if (v.canRetry) unawaited(v.begin(game: true));
                },
                icon: const Icon(Icons.refresh),
                label: const Text('Retry Discord voices'),
              ),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.standalone)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: indicator,
              title: const Text('Discord voices'),
              subtitle: Text(v.status),
              trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
              onTap: () => setState(() => expanded = !expanded),
            ),
          if (widget.standalone) ...[
            Row(
              children: [
                if (v.meter != null) ...[indicator, const SizedBox(width: 12)],
                Expanded(child: Text(v.status)),
              ],
            ),
            const SizedBox(height: 20),
          ],
          if ((widget.standalone || expanded) && v.available) ...[
            if (!v.connected) ...[
              const Text(
                '1. Open Discord and choose New Application. Give your bot a name.',
              ),
              TextButton(
                onPressed: () =>
                    openLink('https://discord.com/developers/applications'),
                child: const Text('Create my bot'),
              ),
              const SizedBox(height: 16),
              const Text(
                '2. Open Bot → Reset Token and copy the token. Leave privileged intents off.',
              ),
              const SizedBox(height: 20),
              const Text('3. Paste the token here. Keep it private.'),
              const SizedBox(height: 12),
              TextField(
                controller: input,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'Personal bot token',
                ),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: locked
                    ? null
                    : () {
                        final secret = input.text.trim();
                        input.clear();
                        unawaited(v.connect(secret));
                      },
                child: Text(v.busy ? 'Connecting…' : 'Connect Discord'),
              ),
            ] else ...[
              const Text(
                'Agree with everyone first. Studio announces recording and saves voices separately. Keep Studio open.',
              ),
              if (!v.active) _calls(v),
              if (v.invite != null && !v.active)
                TextButton(
                  onPressed: () => openLink(v.invite!),
                  child: const Text('Add bot to Discord'),
                ),
              FilledButton(
                onPressed: locked ? null : () => v.active ? v.end() : v.begin(),
                child: Text(
                  v.active ? 'Stop voice recording' : 'Record voices',
                ),
              ),
              if (!v.active)
                TextButton(
                  onPressed: locked ? null : v.forget,
                  child: const Text('Disconnect bot'),
                ),
            ],
          ],
        ],
      );
    },
  );
}
