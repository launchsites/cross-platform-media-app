import 'dart:async';
import 'dart:convert';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'account_connections.dart';

/// Service-derived data is bounded text, never executable overlay content.
class OverlayFeeds {
  OverlayFeeds({
    required this.accounts,
    required this.update,
    required this.onError,
    required this.broadcastId,
  });
  final AccountConnections accounts;
  final Future<void> Function(String id, String text) update;
  final void Function(String message) onError;
  final String? Function(StreamPlatform platform) broadcastId;
  final Map<String, ServiceCancellation> _cancellations = {};
  final Set<Future<void>> _tasks = {};
  bool _closed = false;

  void start(List<Map<String, Object?>> layers) {
    stop();
    for (final layer in layers) {
      if (!{'chat', 'counter'}.contains(layer['kind']) ||
          layer['visible'] == false) {
        continue;
      }
      final platform = StreamPlatform.values
          .where((p) => p.name == layer['servicePlatform'])
          .firstOrNull;
      final client = platform == null ? null : accounts.service(platform);
      if (platform == null || client?.account == null) {
        onError('Connect the account selected for your live overlay.');
        continue;
      }
      final id = layer['id'] as String;
      final cancellation = ServiceCancellation();
      _cancellations[id] = cancellation;
      late final Future<void> task;
      task =
          (layer['kind'] == 'chat'
                  ? _chat(id, client!, platform, cancellation)
                  : _counter(id, client!, platform, cancellation))
              .catchError((Object _) async {
                if (!cancellation.cancelled && !_closed) {
                  try {
                    await update(id, 'Temporarily unavailable');
                  } catch (_) {
                    /* Native diagnostics expose the failed update separately. */
                  }
                  onError(
                    'A live overlay needs its account connection or permission checked. Local recording continues.',
                  );
                }
              })
              .whenComplete(() => _tasks.remove(task));
      _tasks.add(task);
    }
  }

  Future<void> _counter(
    String id,
    StreamServiceClient client,
    StreamPlatform platform,
    ServiceCancellation cancellation,
  ) async {
    while (!cancellation.cancelled && !_closed) {
      final counters = await client.counters(
        broadcastId: broadcastId(platform),
        cancellation: cancellation,
      );
      final count = counters.subscriberCount;
      final text = counters.subscriberCountHidden
          ? 'Subscribers hidden'
          : count == null
          ? 'Subscriber count unavailable'
          : 'Subscribers ${counters.subscriberCountRounded ? '≈ ' : ''}$count';
      cancellation.throwIfCancelled();
      await update(id, text);
      await cancellation.wait(const Duration(seconds: 60));
    }
  }

  Future<void> _chat(
    String id,
    StreamServiceClient client,
    StreamPlatform platform,
    ServiceCancellation cancellation,
  ) async {
    final broadcasts = await client.broadcasts(cancellation: cancellation);
    final requested = broadcastId(platform);
    final selected = broadcasts
        .where((b) => requested != null ? b.id == requested : b.active)
        .firstOrNull;
    final channel = platform == StreamPlatform.twitch
        ? client.account!.login
        : selected?.liveChatId;
    if (channel == null) {
      throw StateError('Choose a live broadcast with chat first.');
    }
    final lines = <ServiceChatEvent>[];
    await update(id, 'Waiting for chat');
    await for (final event in client.watchChat(
      channelOrLiveChatId: channel,
      cancellation: cancellation,
    )) {
      cancellation.throwIfCancelled();
      switch (event.kind) {
        case ChatEventKind.message:
          lines.removeWhere((e) => e.id == event.id);
          lines.add(event);
          while (lines.length > 3) {
            lines.removeAt(0);
          }
        case ChatEventKind.deleteMessage:
          lines.removeWhere((e) => e.id == event.targetMessageId);
        case ChatEventKind.deleteAuthor:
          lines.removeWhere((e) => e.authorId == event.authorId);
        case ChatEventKind.clearChat:
          lines.clear();
      }
      await update(
        id,
        lines.isEmpty
            ? 'Waiting for chat'
            : lines
                  .map(
                    (e) =>
                        '${_bounded(e.displayName ?? '', 32)}: ${_bounded(e.text ?? '', 112)}',
                  )
                  .join('\n'),
      );
    }
  }

  String _bounded(String text, int maximumBytes) {
    var result = '';
    for (final rune in text.runes.where((c) => c >= 32 && c != 127)) {
      final next = result + String.fromCharCode(rune);
      if (utf8.encode(next).length > maximumBytes) break;
      result = next;
    }
    return result;
  }

  void stop() {
    for (final token in _cancellations.values) {
      token.cancel();
    }
    _cancellations.clear();
  }

  Future<void> close() async {
    _closed = true;
    stop();
    await Future.wait(_tasks.toList());
  }
}
