import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:studio_storage/studio_storage.dart' show secureRandomBytes;

/// A Christmas greeting hint, never an access control. Channel members can
/// still see the recording and can test a guessed user ID against this salt.
final class GiftTag {
  const GiftTag._(this.year, this._salt, this._hash);

  final int year;
  final String _salt, _hash;

  // TDLib UserId::MAX_USER_ID in the pinned build.
  static bool validRecipient(int id) => id > 0 && id < (1 << 40);
  static bool validYear(int year) => year >= 2000 && year <= 9999;

  static String _digest(String salt, int year, int id) => sha256
      .convert(utf8.encode('studio.christmas.v1|$salt|$year|$id'))
      .toString();

  factory GiftTag.forRecipient({
    required int telegramUserId,
    required int year,
  }) {
    if (!validRecipient(telegramUserId) || !validYear(year)) {
      throw const FormatException('Invalid Christmas year or recipient.');
    }
    final salt = base64UrlEncode(secureRandomBytes(24));
    return GiftTag._(year, salt, _digest(salt, year, telegramUserId));
  }

  bool matches(int telegramUserId) =>
      validRecipient(telegramUserId) &&
      _digest(_salt, year, telegramUserId) == _hash;

  Map<String, Object> toJson() => {
    'schemaVersion': 1,
    'year': year,
    'salt': _salt,
    'recipientHash': _hash,
  };

  static GiftTag? tryParse(Object? json) {
    if (json is! Map ||
        json.length != 4 ||
        json['schemaVersion'] is! int ||
        json['schemaVersion'] != 1) {
      return null;
    }
    final year = json['year'],
        salt = json['salt'],
        hash = json['recipientHash'];
    if (year is! int ||
        !validYear(year) ||
        salt is! String ||
        salt.length != 32 ||
        !RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(salt) ||
        hash is! String ||
        hash.length != 64 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) {
      return null;
    }
    return GiftTag._(year, salt, hash);
  }
}
