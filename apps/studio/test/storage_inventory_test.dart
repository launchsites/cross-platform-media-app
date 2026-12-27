import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_storage/studio_storage.dart';

void main() {
  test(
    'storage counts playable and recovery media separately without following links',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final root = Directory('${dir.path}/Application Support/Capture/a');
      await root.create(recursive: true);
      await File('${root.path}/Part001.mp4').writeAsBytes([1, 2, 3]);
      await File('${root.path}/Part001.fragmented.mp4').writeAsBytes([1, 2]);
      if (!Platform.isWindows) {
        await Link(
          '${root.path}/linked.mp4',
        ).create('${root.path}/Part001.mp4');
      }
      final usage = await measureStudioFolders({'Library': dir});
      expect(usage, {'Recordings': 3, 'Recording recovery copies': 2});
    },
  );
  test('large file verification works off the UI isolate', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final file = await File(
      '${dir.path}/large',
    ).writeAsBytes(List.filled(2097152, 0));
    expect(
      await sha256File(file),
      '5647f05ec18958947d32874eeb788fa396a05d0bab7c1b71f112ceb7e9b31eee',
    );
  });
}
