part of 'client.dart';

extension StreamServiceChat on StreamServiceClient {
  Future<ChatPage> pollChat({
    required String liveChatId,
    String? pageToken,
    ServiceCancellation? cancellation,
  }) async {
    _signedIn();
    if (!config.readChat)
      throw const StreamServiceException(
        'featureDisabled',
        'Enable read-only chat access before showing a chat overlay.',
      );
    if (config.platform != StreamPlatform.youtube)
      throw const StreamServiceException(
        'unsupportedOperation',
        'Twitch chat uses its read-only WebSocket connection.',
      );
    _safeString(liveChatId, 512);
    if (pageToken != null) _safeString(pageToken, 4096);
    final wait = _chatPollAfter[liveChatId]?.difference(DateTime.now().toUtc());
    if (_chatPolling.contains(liveChatId) ||
        (wait != null && wait > Duration.zero)) {
      throw StreamServiceException(
        'pollTooSoon',
        'Wait for the chat service polling interval before refreshing.',
        retryAfter: wait ?? const Duration(seconds: 1),
      );
    }
    _chatPolling.add(liveChatId);
    try {
      final response = await _authorized(
        'GET',
        _youtube('liveChat/messages', {
          'part': 'id,snippet,authorDetails',
          'liveChatId': liveChatId,
          'maxResults': '200',
          if (pageToken != null) 'pageToken': pageToken,
        }),
        cancellation: cancellation,
      );
      final interval = response.data['pollingIntervalMillis'];
      if (interval is! int || interval < 0 || interval > 3600000)
        throw const StreamServiceException(
          'invalidResponse',
          'The chat service returned an invalid polling interval.',
        );
      final delay = Duration(milliseconds: max(interval, 1000));
      _chatPollAfter[liveChatId] = DateTime.now().toUtc().add(delay);
      final events = <ServiceChatEvent>[];
      for (final item in _items(response.data)) {
        final snippet = _map(item['snippet']);
        final id = _safeString(item['id'], 512);
        final type = snippet['type'];
        final published = snippet['publishedAt'] is String
            ? DateTime.tryParse(snippet['publishedAt'] as String)?.toUtc()
            : null;
        if (type == 'messageDeletedEvent') {
          events.add(
            ServiceChatEvent(
              kind: ChatEventKind.deleteMessage,
              id: id,
              targetMessageId: _safeString(
                _map(snippet['messageDeletedDetails'])['deletedMessageId'],
                512,
              ),
            ),
          );
        } else if (type == 'userBannedEvent') {
          events.add(
            ServiceChatEvent(
              kind: ChatEventKind.deleteAuthor,
              id: id,
              authorId: _safeString(
                _map(
                  _map(snippet['userBannedDetails'])['bannedUserDetails'],
                )['channelId'],
                256,
              ),
            ),
          );
        } else if (type == 'tombstone') {
          events.add(ServiceChatEvent(kind: ChatEventKind.clearChat, id: id));
        } else if (snippet['hasDisplayContent'] == true &&
            snippet['displayMessage'] is String) {
          final author = _map(item['authorDetails']);
          events.add(
            ServiceChatEvent(
              kind: ChatEventKind.message,
              id: id,
              text: _chatText(snippet['displayMessage'], 4096),
              displayName: _chatText(author['displayName'], 256),
              authorId: _safeString(author['channelId'], 256),
              publishedUtc: published,
            ),
          );
        }
      }
      final next = response.data['nextPageToken'];
      return ChatPage(
        events: events,
        nextPageToken: next == null ? null : _safeString(next, 4096),
        pollingInterval: delay,
        offlineAt: response.data['offlineAt'] is String
            ? DateTime.tryParse(response.data['offlineAt'] as String)?.toUtc()
            : null,
      );
    } finally {
      _chatPolling.remove(liveChatId);
    }
  }

  /// Read-only messages and moderation removal notifications. This method never
  /// sends messages, joins unrelated channels, or persists channel chat content.
  /// Network/rate errors stop the stream explicitly; the app may offer Retry.
  Stream<ServiceChatEvent> watchChat({
    required String channelOrLiveChatId,
    ServiceCancellation? cancellation,
  }) {
    final user = _signedIn();
    if (!config.readChat)
      throw const StreamServiceException(
        'featureDisabled',
        'Enable read-only chat access before showing a chat overlay.',
      );
    if (config.platform == StreamPlatform.twitch) {
      _scope('chat:read');
      if (channelOrLiveChatId.toLowerCase() != user.login ||
          !RegExp(r'^[a-z0-9_]{1,25}$').hasMatch(user.login)) {
        throw ArgumentError(
          'Choose the chat for your connected Twitch channel.',
        );
      }
    } else {
      _safeString(channelOrLiveChatId, 512);
    }
    final local = ServiceCancellation();
    late final StreamController<ServiceChatEvent> output;
    output = StreamController<ServiceChatEvent>(
      onListen: () {
        _chatSessions.add(local);
        final remove = cancellation?.listen(local.cancel);
        final removeLifetime = _lifetime.listen(local.cancel);
        late final Future<void> task;
        task = (() async {
          try {
            if (config.platform == StreamPlatform.twitch) {
              await _readTwitchChat(output, local, user);
            } else {
              String? page;
              final seen = <String>{};
              while (!local.cancelled) {
                final result = await pollChat(
                  liveChatId: channelOrLiveChatId,
                  pageToken: page,
                  cancellation: local,
                );
                for (final event in result.events) {
                  if (seen.add(event.id)) output.add(event);
                }
                // Bound memory independently of a long-running livestream.
                if (seen.length > 2000)
                  seen.removeAll(seen.take(seen.length - 1000).toList());
                page = result.nextPageToken;
                if (result.offlineAt != null) break;
                await local.wait(result.pollingInterval);
              }
            }
          } catch (error) {
            if (!local.cancelled && !output.isClosed)
              output.addError(
                error is StreamServiceException
                    ? error
                    : const StreamServiceException(
                        'chatConnection',
                        'Chat disconnected. Check your connection, then retry the overlay.',
                      ),
              );
          } finally {
            remove?.call();
            removeLifetime();
            _chatSessions.remove(local);
            if (!output.isClosed) unawaited(output.close());
          }
        })().whenComplete(() => _chatWork.remove(task));
        _chatWork.add(task);
      },
      onCancel: local.cancel,
    );
    return output.stream;
  }

  Future<void> _readTwitchChat(
    StreamController<ServiceChatEvent> output,
    ServiceCancellation cancellation,
    ServiceAccount user,
  ) async {
    cancellation.throwIfCancelled();
    WebSocket? socket;
    Timer? timeout;
    var abandoned = false;
    final connectionDeadline = ServiceCancellation();
    final disconnected = Completer<void>();
    final remove = cancellation.listen(() {
      connectionDeadline.cancel();
      unawaited(socket?.close() ?? Future<void>.value());
      if (!disconnected.isCompleted) disconnected.complete();
    });
    try {
      final connection = _chatSocketConnector(
        Uri.parse('wss://irc-ws.chat.twitch.tv:443'),
      );
      // If cancellation/deadline wins, close any late connection too.
      unawaited(
        connection.then((value) {
          if (abandoned || cancellation.cancelled || disconnected.isCompleted)
            unawaited(value.close());
        }, onError: (Object _) {}),
      );
      socket = await Future.any([
        connection,
        connectionDeadline
            .wait(const Duration(seconds: 20))
            .then<WebSocket>(
              (_) => throw const StreamServiceException(
                'timeout',
                'Twitch chat did not connect in time.',
              ),
            ),
      ]);
      connectionDeadline.cancel();
      cancellation.throwIfCancelled();
      final connected = socket!;
      connected.pingInterval = const Duration(seconds: 30);
      connected.add('PASS oauth:${_tokens!.accessToken}\r\n');
      connected.add('NICK ${user.login}\r\n');
      connected.add('CAP REQ :twitch.tv/tags twitch.tv/commands\r\n');
      timeout = Timer(const Duration(seconds: 20), () {
        if (!disconnected.isCompleted)
          disconnected.completeError(
            const StreamServiceException(
              'timeout',
              'Twitch chat authorization did not complete in time.',
            ),
          );
        unawaited(connected.close());
      });
      var buffer = '';
      final subscription = connected.listen(
        (frame) {
          try {
            if (frame is! String ||
                frame.length > 65536 ||
                buffer.length + frame.length > 65536)
              throw const StreamServiceException(
                'invalidResponse',
                'The chat service returned an invalid message.',
              );
            buffer += frame;
            while (buffer.contains('\r\n')) {
              final index = buffer.indexOf('\r\n');
              final line = buffer.substring(0, index);
              buffer = buffer.substring(index + 2);
              if (line.startsWith('PING ')) {
                connected.add('PONG ${line.substring(5)}\r\n');
                continue;
              }
              final message = _IrcLine.parse(line);
              if (message == null) continue;
              if (message.command == '001') {
                timeout?.cancel();
                connected.add('JOIN #${user.login}\r\n');
              } else if (message.command == 'RECONNECT') {
                throw const StreamServiceException(
                  'chatReconnect',
                  'Twitch requested a new chat connection. Retry the overlay.',
                );
              } else if (message.command == 'NOTICE') {
                throw const StreamServiceException(
                  'chatAuthorization',
                  'Twitch chat could not authorize this account. Reconnect with read-only chat permission.',
                );
              }
              final event = message.event(user.login);
              if (event != null) output.add(event);
            }
          } catch (error) {
            if (!disconnected.isCompleted) disconnected.completeError(error);
            unawaited(connected.close());
          }
        },
        onError: (Object _) {
          if (!disconnected.isCompleted)
            disconnected.completeError(
              const StreamServiceException(
                'chatConnection',
                'Twitch chat disconnected. Retry the overlay.',
              ),
            );
        },
        onDone: () {
          if (!disconnected.isCompleted) {
            if (cancellation.cancelled)
              disconnected.complete();
            else
              disconnected.completeError(
                const StreamServiceException(
                  'chatConnection',
                  'Twitch chat disconnected. Retry the overlay.',
                ),
              );
          }
        },
      );
      try {
        await disconnected.future;
      } finally {
        await subscription.cancel();
      }
    } finally {
      abandoned = true;
      connectionDeadline.cancel();
      timeout?.cancel();
      remove();
      await socket?.close();
    }
  }
}

final class _IrcLine {
  _IrcLine(
    this.command,
    this.parameters,
    this.trailing,
    this.tags,
    this.prefix,
  );
  final String command, parameters;
  final String? trailing, prefix;
  final Map<String, String> tags;
  static _IrcLine? parse(String line) {
    if (line.length > 16384)
      throw const StreamServiceException(
        'invalidResponse',
        'The chat service returned an oversized message.',
      );
    final match = RegExp(
      r'^(?:@([^ ]+) )?(?::([^ ]+) )?([A-Z0-9]+)(?: (.*))?$',
    ).firstMatch(line);
    if (match == null) return null;
    final tags = <String, String>{};
    for (final tag in (match[1] ?? '').split(';')) {
      final split = tag.indexOf('=');
      if (split > 0)
        tags[tag.substring(0, split)] = tag
            .substring(split + 1)
            .replaceAllMapped(
              RegExp(r'\\(.)'),
              (m) => switch (m[1]) {
                's' => ' ',
                ':' => ';',
                'r' => '\r',
                'n' => '\n',
                final String value => value,
                _ => '',
              },
            );
    }
    final rest = match[4] ?? '';
    final index = rest.indexOf(' :');
    return _IrcLine(
      match[3]!,
      index < 0 ? rest : rest.substring(0, index),
      index < 0 ? null : rest.substring(index + 2),
      tags,
      match[2],
    );
  }

  ServiceChatEvent? event(String channel) {
    if (parameters.split(' ').firstOrNull != '#$channel') return null;
    if (command == 'CLEARMSG') {
      final target = tags['target-msg-id'];
      return target == null
          ? null
          : ServiceChatEvent(
              kind: ChatEventKind.deleteMessage,
              id: 'delete-$target',
              targetMessageId: target,
            );
    }
    if (command == 'CLEARCHAT') {
      final author = tags['target-user-id'];
      return ServiceChatEvent(
        kind: author == null
            ? ChatEventKind.clearChat
            : ChatEventKind.deleteAuthor,
        id: 'clear-${tags['tmi-sent-ts'] ?? ''}-${author ?? ''}',
        authorId: author,
      );
    }
    if (command != 'PRIVMSG' || trailing == null || tags['id'] == null)
      return null;
    final milliseconds = int.tryParse(tags['tmi-sent-ts'] ?? '');
    return ServiceChatEvent(
      kind: ChatEventKind.message,
      id: _safeString(tags['id'], 512),
      authorId: tags['user-id'],
      displayName: _chatText(
        tags['display-name']?.isNotEmpty == true
            ? tags['display-name']
            : prefix?.split('!').first,
        256,
      ),
      text: _chatText(trailing, 4096),
      publishedUtc:
          milliseconds != null &&
              milliseconds >= 0 &&
              milliseconds <= 32503680000000
          ? DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true)
          : null,
    );
  }
}

String _chatText(Object? value, int maximum) {
  if (value is! String || value.length > maximum)
    throw const StreamServiceException(
      'invalidResponse',
      'The chat service returned an invalid message.',
    );
  return value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
}
