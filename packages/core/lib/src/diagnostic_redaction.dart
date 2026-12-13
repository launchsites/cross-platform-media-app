/// Diagnostics are an explicit user export, not telemetry. This helper removes
/// known credential fields, personal fields and local paths recursively. Callers
/// should additionally supply the exact secrets and sandbox paths they know.
library;

Object? redactDiagnostics(
  Object? value, {
  Iterable<String> secrets = const [],
  Iterable<String> privatePaths = const [],
}) => DiagnosticRedactor(
  secrets: secrets,
  privatePaths: privatePaths,
).redact(value);

final class DiagnosticRedactor {
  DiagnosticRedactor({
    Iterable<String> secrets = const [],
    Iterable<String> privatePaths = const [],
    this.maximumDepth = 12,
    this.maximumItems = 2000,
    this.maximumStringLength = 8192,
  }) : _secrets = List.unmodifiable(
         secrets.where((v) => v.isNotEmpty).toList()
           ..sort((a, b) => b.length.compareTo(a.length)),
       ),
       _paths = List.unmodifiable(
         privatePaths.where((v) => v.isNotEmpty).toList()
           ..sort((a, b) => b.length.compareTo(a.length)),
       ) {
    if (maximumDepth < 1 ||
        maximumDepth > 32 ||
        maximumItems < 1 ||
        maximumItems > 100000 ||
        maximumStringLength < 64 ||
        maximumStringLength > 65536 ||
        _secrets.length > 512 ||
        _paths.length > 512)
      throw ArgumentError('Invalid diagnostic redaction bounds.');
  }
  final int maximumDepth, maximumItems, maximumStringLength;
  final List<String> _secrets, _paths;
  static const _removed = '[redacted]';
  static const _secretNames = {
    'password',
    'passphrase',
    'passcode',
    'pin',
    'secret',
    'streamkey',
    'apikey',
    'apihash',
    'clientsecret',
    'authorization',
    'cookie',
    'setcookie',
    'credentials',
    'credential',
    'token',
    'accesstoken',
    'refreshtoken',
    'idtoken',
    'bottoken',
    'session',
    'sessionstring',
    'sessiondata',
    'authkey',
    'authenticationcode',
    'authorizationcode',
    'verificationcode',
    'onetimecode',
    'logincode',
    'code',
    'otp',
    'twofactorcode',
    'twofactorpassword',
    'databaseencryptionkey',
  };
  static const _privateNames = {
    'path',
    'localpath',
    'sourcepath',
    'destinationpath',
    'recordingdirectory',
    'exportdirectory',
    'supportdirectory',
    'homedirectory',
    'privatepath',
    'email',
    'phonenumber',
    'phone',
    'username',
    'creatorname',
    'displayname',
    'serveraddress',
    'hostaddress',
  };
  bool _sensitiveKey(String key) {
    final name = key.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
    return _secretNames.contains(name) ||
        _privateNames.contains(name) ||
        name.endsWith('path') ||
        name.endsWith('password') ||
        name.endsWith('secret') ||
        name.endsWith('token') ||
        name.endsWith('streamkey') ||
        name.endsWith('sessioncredential');
  }

  Object? redact(Object? value) {
    var remaining = maximumItems;
    Object? walk(Object? current, int depth) {
      if (remaining-- <= 0) return '[omitted: diagnostic size limit]';
      if (depth > maximumDepth) return '[omitted: diagnostic depth limit]';
      if (current == null || current is bool || current is int) return current;
      if (current is double) return current.isFinite ? current : '[nonfinite]';
      if (current is String) return redactText(current);
      if (current is Map) {
        final result = <String, Object?>{};
        for (final entry in current.entries) {
          if (remaining <= 0) {
            result['[omitted]'] = 'diagnostic size limit';
            break;
          }
          remaining--;
          final key = entry.key.toString();
          result[redactText(key)] = _sensitiveKey(key)
              ? _removed
              : walk(entry.value, depth + 1);
        }
        return result;
      }
      if (current is Iterable) {
        final result = <Object?>[];
        for (final item in current) {
          if (remaining <= 0) {
            result.add('[omitted: diagnostic size limit]');
            break;
          }
          result.add(walk(item, depth + 1));
        }
        return result;
      }
      return redactText(current.toString());
    }

    return walk(value, 0);
  }

  String redactText(String value) {
    // Never truncate a long secret and accidentally expose a surviving prefix.
    if (value.length > maximumStringLength)
      return '[omitted: long diagnostic value]';
    var text = value;
    for (final secret in _secrets) {
      text = text.replaceAll(secret, _removed);
    }
    for (final path in _paths) {
      text = text.replaceAll(path, _removed);
    }
    text = text.replaceAll(
      RegExp(r'\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false),
      'Bearer $_removed',
    );
    text = text.replaceAll(
      RegExp(r'\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b'),
      _removed,
    );
    text = text.replaceAll(
      RegExp(r'\brtmps?://[^\s<>"\x27]+', caseSensitive: false),
      'rtmp://$_removed',
    );
    text = text.replaceAllMapped(
      RegExp(r'\b([a-z][a-z0-9+.-]*://)[^/\s@]+@', caseSensitive: false),
      (m) => '${m[1]}$_removed@',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'([?&](?:access_token|refresh_token|token|key|api_key|password|secret|code)=)[^&\s]+',
        caseSensitive: false,
      ),
      (m) => '${m[1]}$_removed',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'''\b(password|passphrase|passcode|pin|stream[_ -]?key|api[_ -]?key|api[_ -]?hash|client[_ -]?secret|verification[_ -]?code|auth[_ -]?code|otp|(?:access|refresh|id)[_ -]?token|session(?:[_ -]?(?:data|string))?|authorization|cookie|token)\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;]+)''',
        caseSensitive: false,
      ),
      (m) => '${m[1]}=$_removed',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\b(code\s+(?:is|was)|verification\s+code)\s*[:=]?\s*\d{4,8}\b',
        caseSensitive: false,
      ),
      (m) => '${m[1]} $_removed',
    );
    text = text.replaceAll(RegExp(r'\b[A-Za-z]:[\\/][^\r\n"<>|]*'), _removed);
    text = text.replaceAll(
      RegExp(r'''(?<![A-Za-z0-9:])/(?:[^\s"'<>]+)'''),
      _removed,
    );
    return text;
  }
}
