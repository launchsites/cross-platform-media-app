import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

final class ServiceHttpResponse {
  const ServiceHttpResponse(
    this.statusCode,
    this.data, [
    this.headers = const {},
  ]);
  final int statusCode;
  final Map<String, Object?> data;
  final Map<String, String> headers;
}

/// Dependency boundary for deterministic tests. Application code uses the real
/// IO transport. Provider clients construct every URL from fixed official bases.
abstract interface class StreamHttpTransport {
  Future<ServiceHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ServiceCancellation? cancellation,
  });
}

final class IoStreamHttpTransport implements StreamHttpTransport {
  IoStreamHttpTransport({this.timeout = const Duration(seconds: 20)}) {
    if (timeout <= Duration.zero || timeout > const Duration(minutes: 2)) {
      throw ArgumentError('Choose a bounded service request timeout.');
    }
  }
  final Duration timeout;
  static const allowedHosts = {
    'id.twitch.tv',
    'api.twitch.tv',
    'oauth2.googleapis.com',
    'www.googleapis.com',
  };
  @override
  Future<ServiceHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ServiceCancellation? cancellation,
  }) async {
    if (uri.scheme != 'https' ||
        !allowedHosts.contains(uri.host) ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        !{'GET', 'POST', 'PUT', 'PATCH'}.contains(method) ||
        (body != null && utf8.encode(body).length > 65536)) {
      throw const StreamServiceException(
        'invalidEndpoint',
        'The service request endpoint is not permitted.',
      );
    }
    cancellation?.throwIfCancelled();
    final client = HttpClient()..connectionTimeout = timeout;
    final result = Completer<ServiceHttpResponse>();
    void abort(StreamServiceException error) {
      if (!result.isCompleted) result.completeError(error);
      client.close(force: true);
    }

    final timer = Timer(
      timeout,
      () => abort(
        const StreamServiceException(
          'timeout',
          'The service did not respond in time. Try again.',
        ),
      ),
    );
    final remove = cancellation?.listen(
      () => abort(
        const StreamServiceException(
          'cancelled',
          'The service request was cancelled.',
        ),
      ),
    );
    Future<void> run() async {
      try {
        final request = await client.openUrl(method, uri);
        request.followRedirects = false; // Never forward a bearer token.
        headers.forEach(request.headers.set);
        if (body != null) request.add(utf8.encode(body));
        final response = await request.close();
        final bytes = <int>[];
        await for (final chunk in response) {
          if (bytes.length + chunk.length > 1048576) {
            throw const StreamServiceException(
              'invalidResponse',
              'The service response was too large.',
            );
          }
          bytes.addAll(chunk);
        }
        final text = utf8.decode(bytes);
        final data = text.trim().isEmpty
            ? <String, Object?>{}
            : jsonDecode(text);
        if (data is! Map<String, dynamic>) throw const FormatException();
        final responseHeaders = <String, String>{};
        response.headers.forEach(
          (name, values) =>
              responseHeaders[name.toLowerCase()] = values.join(','),
        );
        if (!result.isCompleted)
          result.complete(
            ServiceHttpResponse(response.statusCode, data, responseHeaders),
          );
      } on StreamServiceException catch (e) {
        if (!result.isCompleted) result.completeError(e);
      } on FormatException {
        if (!result.isCompleted)
          result.completeError(
            const StreamServiceException(
              'invalidResponse',
              'The service returned an unreadable response.',
            ),
          );
      } catch (_) {
        if (!result.isCompleted)
          result.completeError(
            const StreamServiceException(
              'connection',
              'The service could not be reached. Check your connection and try again.',
            ),
          );
      }
    }

    unawaited(run());
    try {
      return await result.future;
    } finally {
      timer.cancel();
      remove?.call();
      client.close(force: true);
    }
  }
}

Duration? serviceRetryAfter(Map<String, String> headers, DateTime now) {
  final retry = headers['retry-after'];
  final seconds = int.tryParse(retry ?? '');
  DateTime? deadline;
  if (seconds != null) {
    deadline = now.add(Duration(seconds: seconds.clamp(0, 86400)));
  } else if (retry != null) {
    try {
      deadline = HttpDate.parse(retry);
    } catch (_) {
      /* Untrusted header. */
    }
  }
  final epoch = int.tryParse(headers['ratelimit-reset'] ?? '');
  if (deadline == null && epoch != null) {
    deadline = DateTime.fromMillisecondsSinceEpoch(
      epoch.clamp(0, 8640000000000) * 1000,
      isUtc: true,
    );
  }
  if (deadline == null) return null;
  return Duration(
    milliseconds: deadline
        .difference(now)
        .inMilliseconds
        .clamp(0, const Duration(days: 1).inMilliseconds),
  );
}
