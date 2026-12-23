import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'nearby_send.dart';
import 'local_identity.dart';

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

/// Listen only while the device picker is open. Never probe address ranges.
final class SendDevice {
  const SendDevice._(this.alias, this.address, this.port, this.fingerprint);
  final String alias, address, fingerprint;
  final int port;

  static SendDevice? announcement(InternetAddress source, List<int> bytes) {
    if (source.type != InternetAddressType.IPv4 || bytes.length > 4096) {
      return null;
    }
    final ip = source.rawAddress;
    if (!(ip[0] == 10 ||
        ip[0] == 192 && ip[1] == 168 ||
        ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31)) {
      return null;
    }
    try {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map || data['protocol'] != 'https') return null;
      final name = data['alias'],
          pin = data['fingerprint'],
          port = data['port'],
          version = data['version'];
      if (name is! String ||
          name.trim().isEmpty ||
          name.length > 64 ||
          RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(name) ||
          version is! String ||
          !RegExp(r'^[23]\.\d+$').hasMatch(version) ||
          port is! int ||
          port < 1024 ||
          port > 65535 ||
          pin is! String ||
          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(pin)) {
        return null;
      }
      return SendDevice._(name.trim(), source.address, port, pin.toLowerCase());
    } on FormatException {
      return null;
    }
  }

  static Stream<SendDevice> discover() {
    RawDatagramSocket? active;
    var cancelled = false;
    late final StreamController<SendDevice> results;
    Future<void> start() async {
      try {
        final socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          53317,
          reuseAddress: true,
        );
        active = socket;
        if (cancelled) {
          socket.close();
          return;
        }
        socket.writeEventsEnabled = false;
        final group = InternetAddress('224.0.0.167');
        var joined = false;
        for (final network in await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        )) {
          try {
            socket.joinMulticast(group, network);
            joined = true;
          } on SocketException {
            continue;
          }
        }
        if (!joined) socket.joinMulticast(group);
        await for (final event in socket) {
          if (event != RawSocketEvent.read) continue;
          final packet = socket.receive();
          if (packet == null) continue;
          final device = announcement(packet.address, packet.data);
          if (!cancelled && device != null) results.add(device);
        }
      } on Exception catch (e) {
        if (!cancelled) results.addError(e);
      } finally {
        active?.close();
        unawaited(results.close());
      }
    }

    results = StreamController<SendDevice>(
      onListen: () => unawaited(start()),
      onCancel: () {
        cancelled = true;
        active?.close();
      },
    );
    return results.stream;
  }
}

enum SendState {
  waiting,
  sending,
  received,
  failed,
  skipped,
  unconfirmed,
  changed,
}

final class SendItem {
  SendItem._(this.path, this.bytes, this.modified, this.hash, this.name);
  final String path, hash;
  final int bytes;
  final DateTime modified;
  final String id = const Uuid().v4();
  final String name;
  SendState state = SendState.waiting;
  int sent = 0;
  String get key => _digest(jsonEncode([name, bytes, hash]));
  Map<String, Object> get metadata => {
    'id': id,
    'fileName': name,
    'size': bytes,
    'sha256': hash,
    'fileType': switch (p.extension(name).toLowerCase()) {
      '.mp4' => 'video/mp4',
      '.wav' => 'audio/wav',
      _ => 'audio/mp4',
    },
  };
  Future<bool> current() async {
    final f = File(path);
    if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file ||
        !p.equals(await f.resolveSymbolicLinks(), path)) {
      return false;
    }
    final s = await f.stat();
    return s.size == bytes && s.modified == modified;
  }
}

final class SendIssue implements Exception {
  const SendIssue(this.message, {this.code = 0});
  final String message;
  final int code;
}

final class SendSession {
  const SendSession(this.id, this.tokens);
  final String id;
  final Map<String, String> tokens;
}

abstract interface class SendTransport {
  Future<SendSession> prepare(List<SendItem> items, String? pin);
  Future<void> upload(
    SendSession session,
    SendItem item,
    void Function(int) progress,
  );
  Future<void> cancel(SendSession session);
  void close();
}

/// LocalSend v2 HTTPS. No proxies, redirects, account keys or persisted tokens.
final class LocalSendClient implements SendTransport {
  LocalSendClient(this.host, this.port, this.fingerprint, LanIdentity identity)
    : _client = HttpClient(context: identity.context),
      _sender = identity.fingerprint {
    _client.findProxy = (_) => 'DIRECT';
    _client.connectionTimeout = const Duration(seconds: 8);
    _client.badCertificateCallback = (cert, h, p) =>
        h == host &&
        p == port &&
        sha256.convert(cert.der).toString() == fingerprint;
  }
  final String host, fingerprint;
  final int port;
  final HttpClient _client;
  final String _sender;

  Future<String> _post(
    String action,
    Map<String, String> query, {
    List<int>? json,
    SendItem? file,
    void Function(int)? progress,
  }) async {
    final uri = Uri(
      scheme: 'https',
      host: host,
      port: port,
      path: '/api/localsend/v2/$action',
      queryParameters: query.isEmpty ? null : query,
    );
    final req = await _client.postUrl(uri).timeout(const Duration(seconds: 12));
    req.followRedirects = false;
    req.bufferOutput = false;
    try {
      if (file != null) {
        req.headers.contentType = ContentType.binary;
        req.contentLength = file.bytes;
        var count = 0;
        Timer? timer;
        void watch() {
          timer?.cancel();
          timer = Timer(
            const Duration(seconds: 40),
            () => req.abort(TimeoutException('Transfer stalled')),
          );
        }

        final stream = File(file.path).openRead(0, file.bytes).map((bytes) {
          watch();
          count += bytes.length;
          progress!(count);
          return bytes;
        });
        watch();
        try {
          await req.addStream(stream);
        } finally {
          timer?.cancel();
        }
      } else if (json != null) {
        req.headers.contentType = ContentType.json;
        req.contentLength = json.length;
        req.add(json);
      } else {
        req.contentLength = 0;
      }
      final response = await req.close().timeout(
        Duration(seconds: action == 'prepare-upload' ? 120 : 35),
      );
      final body = <int>[];
      await for (final bytes in response.timeout(const Duration(seconds: 15))) {
        if (body.length + bytes.length > 512 * 1024) {
          throw const FormatException();
        }
        body.addAll(bytes);
      }
      if (response.statusCode != 200) {
        throw SendIssue(switch (response.statusCode) {
          401 => 'Enter the PIN shown in LocalSend.',
          403 => 'Transfer declined or the session expired.',
          409 => 'LocalSend is busy. Finish the previous transfer first.',
          429 => 'Too many attempts. Wait a moment before trying again.',
          422 => 'The file didn’t match. Try sending it again.',
          204 => 'No files were accepted.',
          _ =>
            'LocalSend couldn’t save the file. Check free space and try again.',
        }, code: response.statusCode);
      }
      return utf8.decode(body);
    } catch (_) {
      req.abort();
      rethrow;
    }
  }

  @override
  Future<SendSession> prepare(List<SendItem> items, String? pin) async {
    final data = jsonDecode(
      await _post(
        'prepare-upload',
        {'pin': ?pin},
        json: utf8.encode(
          jsonEncode({
            'info': {
              'alias': 'Studio on Windows',
              'version': '2.0',
              'deviceType': 'desktop',
              'deviceModel': 'Windows',
              'fingerprint': _sender,
              'port': 53317,
              'protocol': 'https',
              'download': false,
            },
            'files': {for (final f in items) f.id: f.metadata},
          }),
        ),
      ),
    );
    bool valid(Object? s) => s is String && s.isNotEmpty && s.length <= 512;
    if (data is! Map || !valid(data['sessionId']) || data['files'] is! Map) {
      throw const FormatException();
    }
    final tokens = data['files'] as Map;
    return SendSession(data['sessionId'], {
      for (final f in items)
        if (valid(tokens[f.id])) f.id: tokens[f.id] as String,
    });
  }

  @override
  Future<void> upload(
    SendSession session,
    SendItem item,
    void Function(int) progress,
  ) async {
    await _post(
      'upload',
      {
        'sessionId': session.id,
        'fileId': item.id,
        'token': session.tokens[item.id]!,
      },
      file: item,
      progress: progress,
    );
  }

  @override
  Future<void> cancel(SendSession session) async {
    try {
      await _post('cancel', {
        'sessionId': session.id,
      }).timeout(const Duration(seconds: 3));
    } on Exception {
      /* Expired session. */
    }
  }

  @override
  void close() => _client.close(force: true);
}

final class SendBatch {
  SendBatch._(this.folder, this.items);
  final String folder;
  final List<SendItem> items;
  bool _stopped = false;
  SendTransport? _client;
  SendSession? _active;
  bool get sending => _client != null;
  bool get complete => items.every((f) => f.state == SendState.received);
  int get total => items.fold(0, (sum, f) => sum + f.bytes);
  int get transferred => items.fold(0, (sum, f) => sum + f.sent);
  String receiptKey(String fingerprint) =>
      'nearby.v1.${_digest(jsonEncode([folder, fingerprint]))}';
  Map<String, String> get receipts => {
    for (final item in items)
      if (item.state == SendState.received ||
          item.state == SendState.sending ||
          item.state == SendState.unconfirmed)
        item.key: item.state == SendState.received ? 'received' : 'check',
  };
  void restore(Object? data) {
    if (sending) return;
    for (final f in items) {
      final receipt = data is Map ? data[f.key] : null;
      f.state = receipt == 'received'
          ? SendState.received
          : receipt == 'check'
          ? SendState.unconfirmed
          : SendState.waiting;
      f.sent = f.state == SendState.received ? f.bytes : 0;
    }
  }

  static Future<SendBatch> open(
    String folder, {
    bool Function()? stopped,
    void Function(int, int)? progress,
  }) async {
    final paths = await NearbySend.exportFiles(
      folder,
      distinguishSessions: true,
    );
    if (paths.isEmpty) {
      throw const SendIssue('Choose a finished Studio export folder.');
    }
    final files = <SendItem>[];
    final directories = paths.map(p.dirname).toSet().toList();
    for (final path in paths) {
      if (stopped?.call() == true) throw const SendIssue('Stopped.');
      final stat = await File(path).stat();
      final hash = await sha256
          .bind(
            File(path).openRead().map((b) {
              if (stopped?.call() == true) throw const SendIssue('Stopped.');
              return b;
            }),
          )
          .first;
      final prefix = directories.length > 1
          ? 'Session ${directories.indexOf(p.dirname(path)) + 1} - '
          : '';
      final f = SendItem._(
        path,
        stat.size,
        stat.modified,
        hash.toString(),
        prefix + p.basename(path),
      );
      if (!await f.current()) {
        throw const SendIssue('An export changed. Open the folder again.');
      }
      files.add(f);
      progress?.call(files.length, paths.length);
    }
    return SendBatch._(folder, files);
  }

  Future<void> stop() async {
    _stopped = true;
    final session = _active;
    final client = _client;
    if (session != null) await client?.cancel(session);
    client?.close();
  }

  Future<void> send(
    SendTransport client, {
    required void Function() changed,
    required void Function(Map<String, String>) persist,
    String? pin,
  }) async {
    if (sending) throw const SendIssue('Already sending.');
    _stopped = false;
    _client = client;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        final pending = items
            .where(
              (f) =>
                  f.state == SendState.waiting || f.state == SendState.failed,
            )
            .toList();
        if (pending.isEmpty || _stopped) return;
        for (final f in pending) {
          if (!await f.current()) {
            f.state = SendState.changed;
            throw const SendIssue('An export changed. Open the folder again.');
          }
        }
        if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 1));
        if (_stopped) return;
        final session = await client.prepare(pending, pin);
        _active = session;
        var restart = false;
        for (final f in pending) {
          if (_stopped) return;
          if (!session.tokens.containsKey(f.id)) {
            f.state = SendState.skipped;
            continue;
          }
          if (!await f.current()) {
            f.state = SendState.changed;
            await client.cancel(session);
            throw const SendIssue('An export changed. Open the folder again.');
          }
          f.state = SendState.sending;
          f.sent = 0;
          persist(receipts);
          changed();
          for (var retry = 0; retry < 3; retry++) {
            if (_stopped) return;
            try {
              await client.upload(session, f, (n) {
                f.sent = n;
                changed();
              });
              f.state = SendState.received;
              f.sent = f.bytes;
              break;
            } on SendIssue catch (e) {
              f.sent = 0;
              if (e.code == 422 && retry < 2) continue;
              f.state = SendState.failed;
              if (e.code != 500 && e.code != 422) {
                await client.cancel(session);
                rethrow;
              }
              break;
            } on Exception {
              // A lost final response could mean the file actually arrived.
              final incomplete = f.sent < f.bytes;
              f.state = incomplete ? SendState.failed : SendState.unconfirmed;
              f.sent = 0;
              if (!_stopped) await client.cancel(session);
              if (incomplete && !_stopped && attempt == 0) {
                restart = true;
                break;
              }
              rethrow;
            } finally {
              persist(receipts);
              changed();
            }
          }
          if (restart) break;
        }
        _active = null;
        if (!pending.any((f) => f.state == SendState.failed)) break;
      }
    } finally {
      for (final f in items) {
        if (f.state == SendState.sending) {
          f.state = SendState.unconfirmed;
          f.sent = 0;
        }
      }
      _active = null;
      _client = null;
      client.close();
      changed();
    }
  }
}
