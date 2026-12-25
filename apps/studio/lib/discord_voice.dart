import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'application_secrets.dart';
import 'discord_call.dart';
import 'voice_engine.dart';

final voiceTrial =
    const bool.fromEnvironment('STUDIO_VOICE_TRIAL') ||
    (Platform.isWindows && const NativeVoiceEngine().supported);

class VoiceController extends ChangeNotifier {
  VoiceController({
    this.engine = const NativeVoiceEngine(),
    this.makeCall = DiscordCall.new,
    this.vaultFactory,
    this.documents = getApplicationDocumentsDirectory,
    this.apiFactory = DiscordApi.new,
  });
  final VoiceEngine engine;
  final Future<ApplicationSecrets> Function()? vaultFactory;
  final Future<Directory> Function() documents;
  final DiscordApi Function(String) apiFactory;
  final DiscordCall Function(DiscordApi, void Function(String)) makeCall;
  static const _key = 'discord.personal.bot';
  ApplicationSecrets? _vault;
  String? _token;
  String? invite;
  String status = 'Use a personal bot to record your current call.';
  String? folder;
  bool enabled = false, busy = false, saving = false, withGame = false;
  DiscordCall? _call;
  Timer? _timer;
  bool _native = false;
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
      invite = Uri.https('discord.com', '/oauth2/authorize', {
        'client_id': app.id,
        'scope': 'bot',
        'permissions': '1051648',
      }).toString();
      status =
          'Add the bot to one private server, then join voice on your phone.';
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
    if (on && _playing) unawaited(begin(game: true));
    notifyListeners();
  }

  Future<void> begin({bool game = false}) async {
    if (active || busy || saving || !connected || !available) return;
    final call = makeCall(
      apiFactory(_token!),
      (reason) => unawaited(end(reason)),
    );
    _call = call;
    withGame = game;
    status = 'Joining your Discord call…';
    notifyListeners();
    try {
      final config = await call.join().timeout(const Duration(seconds: 35));
      if (_call != call) return;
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
      final dir = await parent.createTemp(prefix);
      if (_call != call) return;
      folder = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
      _native = engine.start({
        ...config,
        'folder': dir.path,
        'leadUs': game ? _positionUs : 0,
      });
      if (!_native) throw const VoiceFailure('Couldn’t open Discord audio.');
      _timer = Timer.periodic(const Duration(milliseconds: 500), (t) {
        final state = engine.state;
        if (state <= 0) {
          unawaited(
            end(switch (state) {
              -2 =>
                'The speakers in the call changed. Check who’s there before retrying.',
              -3 => 'Couldn’t write voice audio. Check free space.',
              _ => 'Discord audio disconnected.',
            }),
          );
          return;
        }
        final next = switch (state) {
          3 => 'Recording voices · ${call.room?.name}',
          2 => 'Listening for voices…',
          _ => 'Connecting audio…',
        };
        if (status != next) {
          status = next;
          notifyListeners();
        }
      });
    } catch (e) {
      if (_call == call) {
        await end(switch (e) {
          VoiceFailure() => e.message,
          TimeoutException() =>
            'Discord took too long to connect. Check your call and try again.',
          _ => 'Discord couldn’t connect.',
        });
      }
    }
  }

  Future<void> end([String reason = '']) async {
    final call = _call;
    if (call == null) return;
    final stopUs = withGame ? _positionUs : 0;
    _call = null;
    withGame = false;
    _timer?.cancel();
    call.close();
    saving = true;
    status = 'Saving voices…';
    notifyListeners();
    try {
      final result = _native ? await engine.stop(timelineUs: stopUs) : 0;
      final saved = switch (result) {
        1 when Platform.isWindows =>
          'Saved in Documents → Studio → Discord Voice → $folder',
        1 => 'Saved in Files → Studio → Discord Voice → $folder',
        0 => 'No voices saved.',
        _ => 'Couldn’t finish the audio. Partial files kept.',
      };
      status = '$reason $saved'.trim();
    } catch (_) {
      status = 'Couldn’t finish voice recording.';
    } finally {
      saving = false;
      _native = false;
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
    if (withGame) unawaited(end());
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
      if (!widget.settings) {
        final toggle = SwitchListTile(
          secondary: const Icon(Icons.headset_mic_outlined),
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
                  if (!value && v.active) unawaited(v.end());
                },
        );
        if (!v.canRetry) return toggle;
        return Column(
          children: [
            toggle,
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
              leading: const Icon(Icons.headset_mic_outlined),
              title: const Text('Discord voices'),
              subtitle: Text(v.status),
              trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
              onTap: () => setState(() => expanded = !expanded),
            ),
          if (widget.standalone) ...[
            Text(v.status),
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
