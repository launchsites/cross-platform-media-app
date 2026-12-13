import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;

/// Serialises UI-process policy changes, so an idle quality/duration adjustment
/// cannot erase the generation armed immediately before StartRecord.
class NativeRecordingPolicy {
  static final Map<String, Future<void>> _queues = {};
  static Future<void> update(File file, Map<String, dynamic> changes) {
    final absolute = p.normalize(file.absolute.path);
    final key = Platform.isWindows ? absolute.toLowerCase() : absolute;
    final previous = _queues[key] ?? Future<void>.value();
    final operation = previous.then((_) async {
      var settings = <String, dynamic>{
        'schemaVersion': 1,
        'durationSeconds': 300,
        'targetBytes': 1700000000,
      };
      if (await file.exists()) {
        if (await file.length() > 65536)
          throw const FormatException('Invalid native recording policy.');
        settings = Map<String, dynamic>.from(
          jsonDecode(await file.readAsString()) as Map,
        );
        if (settings['schemaVersion'] != 1)
          throw const FormatException('Unsupported native recording policy.');
      }
      settings.addAll(changes);
      await file.parent.create(recursive: true);
      final next = File('${file.path}.next');
      await next.writeAsString(jsonEncode(settings), flush: true);
      await next.rename(file.path);
    });
    final tail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    _queues[key] = tail;
    unawaited(
      tail.then((_) {
        if (identical(_queues[key], tail)) _queues.remove(key);
      }),
    );
    return operation;
  }
}
