import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef Json = Map<String, dynamic>;

class VoiceFailure implements Exception {
  const VoiceFailure(this.message);
  final String message;
}

class DiscordApi {
  DiscordApi(this._secret);
  final String _secret;

  Future<Json> request(String path, {String method = 'GET', Json? body}) async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final r = await http.openUrl(
        method,
        Uri.https('discord.com', '/api/v10$path'),
      );
      r.followRedirects = false;
      r.headers.set(
        HttpHeaders.userAgentHeader,
        'DiscordBot (https://github.com/launchsites/cross-platform-media-app, 0.3.1)',
      );
      r.headers.set(HttpHeaders.acceptHeader, 'application/json');
      r.headers.set('Authorization', 'Bot $_secret');
      if (body != null) {
        r.headers.contentType = ContentType.json;
        r.write(jsonEncode(body));
      }
      final response = await r.close().timeout(const Duration(seconds: 10));
      if (response.statusCode == 401) {
        throw const VoiceFailure('Check the bot token in Discord.');
      }
      if (response.statusCode == 403) {
        int? code;
        try {
          final data = jsonDecode(
            await response
                .transform(utf8.decoder)
                .join()
                .timeout(const Duration(seconds: 5)),
          );
          code = data['code'] as int?;
        } catch (_) {}
        throw VoiceFailure(switch (code) {
          50001 =>
            'Studio cannot access the voice channel. Check View Channel and Connect.',
          50013 => 'Allow Studio to send messages in the voice channel chat.',
          _ => 'Discord declined the request (403, ${code ?? "unknown"}).',
        });
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw const VoiceFailure(
          'Discord couldn’t complete that request. Try again later.',
        );
      }
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 8));
      return text.isEmpty ? <String, dynamic>{} : jsonDecode(text) as Json;
    } finally {
      http.close(force: true);
    }
  }

  // A discovery probe and a real call each use IDENTIFY. Serialize them
  // across API instances without retaining tokens.
  static final _ticks = Stopwatch()..start();
  static int _next = 0;
  Future<void> beforeIdentify() async {
    final delay = _next - _ticks.elapsedMilliseconds;
    if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
    if (_next > _ticks.elapsedMilliseconds) return beforeIdentify();
    _next = _ticks.elapsedMilliseconds + 5100;
  }

  Future<WebSocket> openGateway() =>
      WebSocket.connect('wss://gateway.discord.gg/?v=10&encoding=json');

  Future<({String id, String owner})> identity() async {
    final app = await request('/oauth2/applications/@me');
    final owner = app['owner']?['id'];
    if (app['team'] != null || owner is! String || app['id'] is! String) {
      throw const VoiceFailure('Use a personal Discord bot you own.');
    }
    return (id: app['id'] as String, owner: owner);
  }
}

class VoiceRoom {
  VoiceRoom(
    this.guild,
    this.channel,
    this.members,
    this.name,
    this._overwrites,
    this._permissions,
  );

  final String _overwrites;
  final Map<String, String> _permissions;

  // Discord also sends CHANNEL_UPDATE for cosmetic edits. Compare the
  // permission snapshot independently of the order in the gateway payload.
  static String _rules(Json channel) {
    final rules = [
      for (final item in channel['permission_overwrites'] as List)
        jsonEncode([item['type'], item['id'], item['allow'], item['deny']]),
    ]..sort();
    return jsonEncode(rules);
  }

  bool accessChanged(String event, Json data) {
    if (event == 'CHANNEL_UPDATE' && data['id'] == channel) {
      return data['type'] != 2 ||
          data['permission_overwrites'] is! List ||
          _rules(data) != _overwrites;
    }
    if (event == 'GUILD_ROLE_UPDATE') {
      final role = data['role'];
      return role is! Json ||
          role['permissions'] is! String ||
          role['permissions'] != _permissions[role['id']];
    }
    return event == 'GUILD_ROLE_DELETE';
  }

  final String guild, channel, name;
  final Set<String> members;

  static bool canJoin(
    Json guild,
    Json room,
    Json member,
    String owner, {
    bool post = false,
  }) {
    if (guild['owner_id'] == owner) return true;
    final roles = {guild['id'], ...member['roles'] as List};
    int bits = 0;
    for (final role in guild['roles'] as List) {
      if (roles.contains(role['id'])) {
        bits |= int.parse(role['permissions'] as String);
      }
    }
    if ((bits & 8) != 0) return true;
    final rules = room['permission_overwrites'] as List;
    // Apply everyone, aggregate role overrides, then individual overrides.
    for (final level in [0, 1, 2]) {
      int allow = 0, deny = 0;
      for (final rule in rules) {
        final id = rule['id'];
        final applies = switch (level) {
          0 => id == guild['id'],
          1 => rule['type'] == 0 && id != guild['id'] && roles.contains(id),
          _ => rule['type'] == 1 && id == owner,
        };
        if (applies) {
          allow |= int.parse(rule['allow'] as String);
          deny |= int.parse(rule['deny'] as String);
        }
      }
      bits = (bits & ~deny) | allow;
    }
    final necessary = (1 << 10) | (1 << 20) | (post ? 1 << 11 : 0);
    return (bits & necessary) == necessary;
  }

  // Only the bot owner's current private-server call is eligible.
  static VoiceRoom select(Json guild, String owner, String bot) {
    final states = (guild['voice_states'] as List).cast<Json>();
    final ch = states
        .where((s) => s['user_id'] == owner)
        .firstOrNull?['channel_id'];
    if (ch is! String) {
      throw const VoiceFailure('Join voice on your phone, then try again.');
    }
    final room = (guild['channels'] as List)
        .cast<Json>()
        .where((c) => c['id'] == ch && c['type'] == 2)
        .firstOrNull;
    if (room == null) {
      throw const VoiceFailure('Choose a regular Discord voice channel.');
    }
    final ownerMember =
        states.firstWhere((s) => s['user_id'] == owner)['member'] ??
        (guild['members'] as List? ?? [])
            .cast<Json>()
            .where((m) => m['user']['id'] == owner)
            .firstOrNull;
    if (ownerMember is! Json || !canJoin(guild, room, ownerMember, owner)) {
      throw const VoiceFailure(
        'You need permission to view and join this channel.',
      );
    }
    final current = states.where((s) => s['channel_id'] == ch).toList();
    if (states.any((s) => s['user_id'] == bot && s['channel_id'] != null)) {
      throw const VoiceFailure('Your bot is already in a call.');
    }
    final users = {
      for (final m in (guild['members'] as List? ?? []).cast<Json>())
        m['user']['id']: m['user'],
    };
    final self = (guild['members'] as List? ?? [])
        .cast<Json>()
        .where((m) => m['user']['id'] == bot)
        .firstOrNull;
    if (self != null && !canJoin(guild, room, self, bot, post: true)) {
      throw VoiceFailure(
        canJoin(guild, room, self, bot)
            ? 'Allow Studio to send messages in this voice channel.'
            : 'Allow Studio to view and connect to this voice channel.',
      );
    }
    for (final state in current) {
      final u = state['member']?['user'] ?? users[state['user_id']];
      if (u == null || u['id'] != state['user_id'] || u['bot'] == true) {
        throw const VoiceFailure(
          'Check who’s in the call. Other bots aren’t supported.',
        );
      }
    }
    if (current.length > 4) {
      throw const VoiceFailure('This trial supports up to four people.');
    }
    return VoiceRoom(
      guild['id'] as String,
      ch,
      current.map((s) => s['user_id'] as String).toSet(),
      room['name'] as String,
      _rules(room),
      {
        for (final role in guild['roles'] as List)
          role['id'] as String: role['permissions'] as String,
      },
    );
  }
}

class DiscordCall {
  DiscordCall(this.api, this.onLost);
  final DiscordApi api;
  final void Function(String) onLost;
  final _ready = Completer<Json>();
  WebSocket? _socket;
  Timer? _heartbeat, _discovery;
  final _pendingGuilds = <String>{};
  final _matches = <String, VoiceRoom>{};
  final choices = <String, String>{};
  String? preferredChannel, _unavailable;
  bool discoverOnly = false, _decided = false;

  void _decide() {
    if (_decided || closed || _ready.isCompleted) return;
    _decided = true;
    _discovery?.cancel();
    if (_matches.isEmpty) {
      _fail(
        _unavailable ??
            'Join a voice channel with the bot owner’s account, then retry.',
      );
      return;
    }
    if (discoverOnly) {
      _ready.complete(<String, dynamic>{});
      return;
    }
    final selected = preferredChannel == null
        ? (_matches.length == 1 ? _matches.values.single : null)
        : _matches[preferredChannel];
    if (selected == null) {
      _fail('Choose your current call in Studio and retry.');
      return;
    }
    room = selected;
    try {
      checkRoom(selected);
      unawaited(_announce());
    } on VoiceFailure catch (e) {
      _fail(e.message);
    }
  }

  String? get onlyCall =>
      _matches.length == 1 ? choices[_matches.keys.single] : null;
  VoiceRoom? room;
  String? _bot, _owner, _session, _endpoint, _voiceToken, _post;
  bool closed = false, _ack = true, _requested = false;
  int? _sequence;

  void _send(int op, Object? d) {
    _socket?.add(jsonEncode({'op': op, 'd': d}));
  }

  String lastEvent = 'connecting';
  bool transient = false;
  void _lost(String reason) {
    transient = true;
    _fail(reason);
  }

  void _fail(String reason) {
    if (closed) return;
    if (!_ready.isCompleted) {
      _ready.completeError(VoiceFailure(reason));
    } else {
      onLost(reason);
    }
  }

  Future<Json> join() async {
    final identity = await api.identity();
    if (closed) throw const VoiceFailure('Cancelled');
    _bot = identity.id;
    _owner = identity.owner;
    final socket = await api.openGateway();
    if (closed) {
      await socket.close();
      throw const VoiceFailure('Cancelled');
    }
    _socket = socket;
    socket.listen(
      (frame) {
        if (closed) return;
        try {
          _event(jsonDecode(frame as String) as Json);
        } on VoiceFailure catch (e) {
          _fail(e.message);
        } catch (_) {
          _fail('Discord sent an unexpected update.');
        }
      },
      onDone: () {
        lastEvent = 'close ${socket.closeCode}';
        if ({4004, 4010, 4011, 4012, 4013, 4014}.contains(socket.closeCode)) {
          _fail(
            'Discord rejected this bot connection. Check the bot settings.',
          );
        } else {
          _lost('Discord disconnected.');
        }
      },
      onError: (_) => _lost('Discord connection lost.'),
    );
    return _ready.future.timeout(const Duration(seconds: 25));
  }

  void _event(Json frame) {
    _sequence = frame['s'] as int? ?? _sequence;
    final op = frame['op'];
    lastEvent = 'op ${op is int ? op : -1}';
    if (op == 11) {
      _ack = true;
      return;
    }
    if (op == 1) {
      _send(1, _sequence);
      return;
    }
    if (op == 7 || op == 9) {
      _lost('Discord session ended.');
      return;
    }
    if (op == 10) {
      final interval = frame['d']['heartbeat_interval'] as int;
      _heartbeat?.cancel();
      _heartbeat = Timer.periodic(Duration(milliseconds: interval), (t) {
        if (!_ack) {
          lastEvent = 'missing heartbeat ack';
          _lost('Discord connection lost.');
          return;
        }
        _ack = false;
        try {
          _send(1, _sequence);
        } catch (_) {
          _lost('Discord connection lost.');
        }
      });
      unawaited(_identify());
      return;
    }
    if (op != 0) return;
    _dispatch(frame);
  }

  Future<void> _identify() async {
    try {
      await api.beforeIdentify();
      if (closed || _ready.isCompleted) return;
      _send(2, {
        'token': api._secret,
        'intents': 129,
        'properties': {'os': 'ios', 'browser': 'Studio', 'device': 'Studio'},
      });
    } catch (_) {
      _lost('Discord connection lost.');
    }
  }

  void _dispatch(Json frame) {
    final d = frame['d'] as Json;
    final event = frame['t'];
    if (event is String && RegExp(r'^[A-Z_]{1,48}$').hasMatch(event)) {
      lastEvent = event;
    }
    if (event == 'READY') {
      if (d['user']['id'] != _bot) {
        throw const VoiceFailure('Check your personal bot.');
      }
      _pendingGuilds.addAll(
        (d['guilds'] as List).cast<Json>().map((g) => g['id'] as String),
      );
      if (_pendingGuilds.isEmpty) {
        throw const VoiceFailure('Add your bot to your Discord server.');
      }
      _discovery = Timer(const Duration(seconds: 5), _decide);
      return;
    }
    if (event == 'GUILD_CREATE') {
      if (_decided) {
        if (d['id'] == room?.guild) {
          throw const VoiceFailure(
            'Discord refreshed your server. Retry voices.',
          );
        }
        return;
      }
      if (!_pendingGuilds.remove(d['id'])) return;
      if (d['unavailable'] != true) {
        if (discoverOnly) {
          final members = (d['members'] as List? ?? []).cast<Json>();
          final owner = members
              .where((m) => m['user']?['id'] == _owner)
              .firstOrNull;
          final self = members
              .where((m) => m['user']?['id'] == _bot)
              .firstOrNull;
          if (self != null && owner != null) {
            for (final channel in (d['channels'] as List? ?? []).cast<Json>()) {
              if (channel['type'] == 2 &&
                  VoiceRoom.canJoin(d, channel, owner, _owner!) &&
                  VoiceRoom.canJoin(d, channel, self, _bot!, post: true)) {
                choices[channel['id'] as String] =
                    "${d['name'] ?? 'Discord'} · ${channel['name']} (join on phone)";
              }
            }
          }
        }
        final states = (d['voice_states'] as List? ?? []).cast<Json>();
        if (states.any(
          (v) => v['user_id'] == _owner && v['channel_id'] is String,
        )) {
          try {
            // Keep the owner's channel visible even when a second bot
            // session or a temporary permission problem prevents joining.
            final ownerChannel = states.firstWhere(
              (v) => v['user_id'] == _owner,
            )['channel_id'];
            for (final c in (d['channels'] as List? ?? []).cast<Json>()) {
              if (c['id'] == ownerChannel && c['type'] == 2) {
                choices[ownerChannel as String] =
                    "${d['name'] ?? 'Discord'} · ${c['name']} (unavailable)";
              }
            }
            final selected = VoiceRoom.select(d, _owner!, _bot!);
            _matches[selected.channel] = selected;
            choices[selected.channel] =
                "${d['name'] ?? 'Discord'} · ${selected.name} (${selected.members.length})";
          } on VoiceFailure catch (e) {
            _unavailable = e.message;
          }
        }
      }
      if (_pendingGuilds.isEmpty) _decide();
      return;
    }
    if (!_decided &&
        _matches.values.any(
          (r) => r.guild == (event == 'GUILD_DELETE' ? d['id'] : d['guild_id']),
        ) &&
        {
          'VOICE_STATE_UPDATE',
          'GUILD_DELETE',
          'CHANNEL_DELETE',
          'CHANNEL_UPDATE',
          'GUILD_ROLE_UPDATE',
          'GUILD_ROLE_DELETE',
          'GUILD_MEMBER_UPDATE',
        }.contains(event)) {
      throw const VoiceFailure('Your call changed. Check it and retry.');
    }
    final r = room;
    if (r == null) return;
    if ((event == 'GUILD_DELETE' && d['id'] == r.guild) ||
        (event == 'CHANNEL_DELETE' && d['id'] == r.channel)) {
      throw const VoiceFailure('Discord channel unavailable.');
    }
    if (d['guild_id'] != r.guild) return;
    if (event != null && r.accessChanged(event as String, d)) {
      throw const VoiceFailure('Channel permissions changed.');
    }
    if (event == 'GUILD_MEMBER_UPDATE' &&
        (d['user']?['id'] == _owner || d['user']?['id'] == _bot)) {
      throw const VoiceFailure('Discord membership changed.');
    }
    if (event == 'VOICE_STATE_UPDATE') {
      final id = d['user_id'];
      final here = d['channel_id'] == r.channel;
      if (id == _bot) {
        if (!here || !_requested) {
          throw const VoiceFailure('Your bot left the channel.');
        }
        _session = d['session_id'] as String;
      } else if (here != r.members.contains(id)) {
        throw const VoiceFailure(
          'The people in the call changed. Check before recording again.',
        );
      }
    }
    if (event == 'VOICE_SERVER_UPDATE' && _requested) {
      final endpoint = (d['endpoint'] as String?)?.replaceFirst(
        RegExp(r':443$'),
        '',
      );
      if (_ready.isCompleted || endpoint == null) {
        if (endpoint != null &&
            endpoint == _endpoint &&
            d['token'] == _voiceToken) {
          return;
        }
        _lost('Discord changed voice servers.');
        return;
      }
      _endpoint = endpoint;
      _voiceToken = d['token'] as String;
    }
    if (_endpoint != null && _session != null && !_ready.isCompleted) {
      _ready.complete({
        'endpoint': _endpoint,
        'token': _voiceToken,
        'session': _session,
        'bot': _bot,
        'guild': r.guild,
        'channel': r.channel,
        'members': r.members.toList(),
      });
    }
  }

  VoiceRoom? reconnectRoom;
  void checkRoom(VoiceRoom selected) {
    final previous = reconnectRoom;
    if (previous != null &&
        (previous.guild != selected.guild ||
            previous.channel != selected.channel ||
            previous.members.length != selected.members.length ||
            !previous.members.containsAll(selected.members))) {
      throw const VoiceFailure(
        'The call changed. Check who’s there before retrying.',
      );
    }
  }

  Future<void> _announce() async {
    final r = room!;
    try {
      final post = await api.request(
        '/channels/${r.channel}/messages',
        method: 'POST',
        body: {
          'content':
              '🔴 Studio is starting a voice recording. Voices are saved on the recording device. Leaving or joining ends this session.',
        },
      );
      _post = post['id'] as String;
      if (closed) {
        await _endNotice();
        return;
      }
      _requested = true;
      _send(4, {
        'guild_id': r.guild,
        'channel_id': r.channel,
        'self_mute': true,
        'self_deaf': false,
      });
    } on VoiceFailure catch (e) {
      _fail(e.message);
    } catch (_) {
      _fail('Couldn’t show the recording notice in Discord.');
    }
  }

  Future<void> _endNotice() async {
    if (_post == null) return;
    try {
      await api.request(
        '/channels/${room!.channel}/messages/$_post',
        method: 'PATCH',
        body: {'content': 'Studio voice session ended.'},
      );
    } catch (_) {}
  }

  void close() {
    if (closed) return;
    closed = true;
    _discovery?.cancel();
    _heartbeat?.cancel();
    if (_requested) {
      try {
        _send(4, {
          'guild_id': room!.guild,
          'channel_id': null,
          'self_mute': true,
          'self_deaf': false,
        });
      } catch (_) {}
    }
    unawaited(_socket?.close(WebSocketStatus.normalClosure));
    if (!_ready.isCompleted && _socket != null) {
      _ready.completeError(const VoiceFailure('Cancelled'));
    }
    unawaited(_endNotice());
  }
}
