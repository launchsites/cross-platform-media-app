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
      // Windows readers/antivirus can briefly deny replacement of the existing
      // policy. Retry only this already-flushed stage; never delete the current
      // policy or expose an in-place partial JSON write.
      for (var attempt = 0; ; attempt++) {
        try {
          await next.rename(file.path);
          break;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows ||
              !{5, 32, 33}.contains(error.osError?.errorCode) ||
              attempt >= 7)
            rethrow;
          await Future<void>.delayed(
            Duration(milliseconds: 25 * (attempt + 1)),
          );
        }
      }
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
