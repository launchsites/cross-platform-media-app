import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/gift_tag.dart';

void main() {
  const id = 987654321012;
  GiftTag make() => GiftTag.forRecipient(telegramUserId: id, year: 2026);

  test('gift tags use independent salts and bind the recipient and year', () {
    final first = make().toJson(), second = make().toJson();
    expect(
      first.keys,
      unorderedEquals(['schemaVersion', 'salt', 'year', 'recipientHash']),
    );
    expect(first['salt'], isNot(second['salt']));
    expect(first['recipientHash'], isNot(second['recipientHash']));
    final encoded = jsonEncode(first);
    expect(encoded, isNot(contains(id.toString())));
    final tag = GiftTag.tryParse(jsonDecode(encoded))!;
    expect(tag.year, 2026);
    expect(tag.matches(id), isTrue);
    expect(tag.matches(id + 1), isFalse);
    expect(tag.matches(-id), isFalse);
    expect(GiftTag.tryParse({...first, 'year': 2027})!.matches(id), isFalse);
    expect(
      GiftTag.tryParse({...first, 'salt': second['salt']})!.matches(id),
      isFalse,
    );
  });

  test(
    'rejects invalid recipients, invalid years and unexpected remote fields',
    () {
      for (final bad in [-1, 0, 1 << 40]) {
        expect(
          () => GiftTag.forRecipient(telegramUserId: bad, year: 2026),
          throwsFormatException,
        );
      }
      expect(
        () => GiftTag.forRecipient(telegramUserId: id, year: 0),
        throwsFormatException,
      );
      final json = make().toJson();
      for (final invalid in [
        null,
        1,
        [],
        {},
        {...json, 'id': id},
        {...json, 'schemaVersion': 1.0},
        {...json, 'schemaVersion': 2},
        {...json, 'year': '2026'},
        {...json, 'year': 10000},
        {...json, 'salt': '!' * 32},
        {...json, 'recipientHash': 'A' * 64},
        {...json, 'recipientHash': null},
      ]) {
        expect(GiftTag.tryParse(invalid), isNull);
      }
    },
  );
}
