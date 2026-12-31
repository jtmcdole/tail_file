import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

import 'utils/test_helpers.dart';
import 'utils/win32_test_io.dart';

void main() {
  group('LoneWriter', () {
    final f = TailFixture();

    test('closes rewrite handle when open switches to another file', () async {
      final f1 = path.join(f.temp.path, 'writer_handle_1.log');
      final f2 = path.join(f.temp.path, 'writer_handle_2.log');
      await writeLineAndClose(f.writer, f1, 'initial');

      await f.writer.rewrite(f1, 'abc\n');
      await f.writer.open(f2);
      await f.writer.write('next\n');

      if (Platform.isLinux) {
        expect(_openFdTargets(f.writer.pid), isNot(contains(f1)));
      }
      if (Platform.isWindows) {
        expect(canOpenExclusively(f1), isTrue);
      }

      await File(f1).delete();
      await f.writer.close();
      await f.writer.quit();
    });
  });
}

List<String> _openFdTargets(int pid) {
  final targets = <String>[];
  for (final entity in Directory(
    '/proc/$pid/fd',
  ).listSync(followLinks: false)) {
    if (entity is Link) {
      try {
        targets.add(entity.targetSync());
      } on FileSystemException {
        // Ephemeral descriptor closed between listSync and targetSync.
      }
    }
  }
  return targets;
}
