import 'dart:async';

enum StreamPlatform { twitch, youtube }

enum OAuthClientPlatform { desktop, ios }

/// Public client IDs identify this application; they are not account secrets.
/// Request optional scopes only when the user enables the corresponding feature.
final class StreamServiceConfig {
  StreamServiceConfig({
    required this.platform,
    required this.clientId,
    required this.clientPlatform,
    this.manageBroadcasts = true,
    this.readChat = false,
    this.readSubscribers = false,
    this.readStreamKey = false,
  }) {
    if (clientId.isEmpty ||
        clientId.length > 256 ||
        !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(clientId)) {
      throw ArgumentError('Configure a registered application client ID.');
    }
  }
  final StreamPlatform platform;
  final String clientId;
  final OAuthClientPlatform clientPlatform;
  final bool manageBroadcasts, readChat, readSubscribers, readStreamKey;
  Set<String> get scopes => Set.unmodifiable(
    platform == StreamPlatform.twitch
        ? {
            if (manageBroadcasts) 'channel:manage:broadcast',
            if (readChat) 'chat:read',
            if (readSubscribers) 'channel:read:subscriptions',
            if (readStreamKey) 'channel:read:stream_key',
          }
        : {
            manageBroadcasts
                ? 'https://www.googleapis.com/auth/youtube.force-ssl'
                : 'https://www.googleapis.com/auth/youtube.readonly',
          },
  );
}

/// Implement with Keychain/Windows credential protection. Never use preferences
/// or an ordinary SQLite/text file. Implementations must atomically replace the
/// complete value so a refresh-token rotation survives application restarts.
abstract interface class StreamTokenStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

final class StreamServiceException implements Exception {
  const StreamServiceException(
    this.code,
    this.message, {
    this.statusCode,
    this.retryAfter,
  });
  final String code, message;
  final int? statusCode;
  final Duration? retryAfter;
  @override
  String toString() => message;
}

/// Explicit cancellation closes in-flight HTTP/chat connections and timer waits.
final class ServiceCancellation {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};
  bool get cancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  void throwIfCancelled() {
    if (_cancelled)
      throw const StreamServiceException(
        'cancelled',
        'The service request was cancelled.',
      );
  }

  /// Returns a function that removes the listener after an operation completes.
  void Function() listen(void Function() callback) {
    if (_cancelled) {
      callback();
      return () {};
    }
    _listeners.add(callback);
    return () => _listeners.remove(callback);
  }

  Future<void> wait(Duration delay) async {
    throwIfCancelled();
    final done = Completer<void>();
    final timer = Timer(delay, done.complete);
    final remove = listen(() {
      if (!done.isCompleted)
        done.completeError(
          const StreamServiceException(
            'cancelled',
            'The service request was cancelled.',
          ),
        );
    });
    try {
      await done.future;
    } finally {
      timer.cancel();
      remove();
    }
  }
}

final class ServiceAccount {
  ServiceAccount({
    required this.platform,
    required this.id,
    required this.displayName,
    required this.login,
    required Set<String> grantedScopes,
    this.broadcasterType,
  }) : grantedScopes = Set.unmodifiable(grantedScopes);
  final StreamPlatform platform;
  final String id, displayName, login;
  final String? broadcasterType;
  final Set<String> grantedScopes;
  @override
  String toString() => '${platform.name} account';
}

final class ServiceBroadcast {
  const ServiceBroadcast({
    required this.id,
    required this.title,
    required this.active,
    this.liveChatId,
    this.boundStreamId,
    this.scheduledStartUtc,
  });
  final String id, title;
  final bool active;
  final String? liveChatId, boundStreamId;
  final DateTime? scheduledStartUtc;
}

enum StreamingEligibilityState { available, needsSetup, unknown }

final class StreamingEligibility {
  const StreamingEligibility(this.state, this.message);
  final StreamingEligibilityState state;

  /// An API check cannot promise that a platform will accept an actual stream.
  final String message;
}

/// Secret returned only after an explicit account-authorized request. Never
/// serialize this object to diagnostics; its string representation is redacted.
final class ServiceIngest {
  const ServiceIngest({required this.streamKey, this.rtmpsEndpoint});
  final String streamKey;
  final Uri? rtmpsEndpoint;
  @override
  String toString() => 'ServiceIngest(<redacted>)';
}

final class OverlayCounters {
  const OverlayCounters({
    required this.measuredUtc,
    this.subscriberCount,
    this.viewerCount,
    this.subscriberCountRounded = false,
    this.subscriberCountHidden = false,
  });
  final DateTime measuredUtc;
  final int? subscriberCount, viewerCount;

  /// YouTube's public subscriber counts are rounded, never exact live totals.
  final bool subscriberCountRounded, subscriberCountHidden;
}

enum ChatEventKind { message, deleteMessage, deleteAuthor, clearChat }

final class ServiceChatEvent {
  const ServiceChatEvent({
    required this.kind,
    required this.id,
    this.authorId,
    this.displayName,
    this.text,
    this.publishedUtc,
    this.targetMessageId,
  });
  final ChatEventKind kind;
  final String id;
  final String? authorId, displayName, text, targetMessageId;
  final DateTime? publishedUtc;
}

final class ChatPage {
  ChatPage({
    required List<ServiceChatEvent> events,
    required this.nextPageToken,
    required this.pollingInterval,
    this.offlineAt,
  }) : events = List.unmodifiable(events);
  final List<ServiceChatEvent> events;
  final String? nextPageToken;
  final Duration pollingInterval;
  final DateTime? offlineAt;
}
