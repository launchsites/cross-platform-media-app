import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/generate_scrub_pack.dart';

void main() {
  test('desktop seek decodes distinct frames without sidecar files', () async {
    final folder = await Directory.systemTemp.createTemp();
    addTearDown(() => folder.delete(recursive: true));
    final source = File('${folder.path}/sample.mp4');
    final tool = Platform.environment['STUDIO_TEST_FFMPEG']!;
    final created = await Process.run(tool, [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x180:rate=10:duration=3',
      '-c:v',
      'mpeg4',
      source.path,
    ]);
    expect(created.exitCode, 0, reason: created.stderr.toString());
    final first = await desktopPreviewFrame(
      tool,
      source,
      Duration.zero,
      () => true,
    );
    final second = await desktopPreviewFrame(
      tool,
      source,
      const Duration(milliseconds: 1500),
      () => true,
    );
    expect(first, isNotNull);
    expect(second, isNotNull);
    expect(second, isNot(equals(first)));
    expect(second!.length, lessThanOrEqualTo(65536));
    expect(
      await desktopPreviewFrame(tool, source, Duration.zero, () => false),
      isNull,
    );
    expect(await folder.list().length, 1);
  }, skip: !Platform.environment.containsKey('STUDIO_TEST_FFMPEG'));
}
