import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

import 'utils/test_helpers.dart';

void main() {
  group('tailing a file', () {
    final f = TailFixture(logging: true);

    test("which doesn't exist puts an error on the stream", () {
      f.tail = TailFile(File(path.join(f.temp.path, 'missing')));
      expect(f.tail.stream, emitsError(isArgumentError));
    });

    test("records end position of file", () async {
      final filePath = path.join(f.temp.path, 'end_pos');
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <Uint8List>[];
      f.tail = TailFile(File(filePath));
      f.tail.stream.listen((data) => emitted.add(data));
      await waitForPosition(f.tail, 11);

      expect(f.tail.position, equals(11));
    });

    test("only returns new additions when asked", () async {
      final filePath = path.join(f.temp.path, 'new_additions');
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.write('second line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <Uint8List>[];
      f.tail = TailFile(File(filePath));
      f.tail.stream.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 23);
      await Future<void>.delayed(Duration(milliseconds: 50));

      await f.writer.open(filePath);
      await f.writer.write('1234');
      await f.writer.flush();
      await f.writer.close();
      await f.writer.quit();

      await Future<void>.delayed(Duration(milliseconds: 100));

      expect(emitted, [Uint8List.fromList('1234'.codeUnits)]);
    });

    test("handles non-closed file writes", () async {
      // This test exists becausae "file modified" doesn't happen on parent
      // directories (for me) on Linux.

      final filePath = path.join(f.temp.path, 'new_additions_sync');
      f.writer.logging = true;

      print(
        '[${DateTime.now().millisecondsSinceEpoch} test]: launching external process writer',
      );
      await f.writer.start();
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.write('second line\n');
      await f.writer.flush();

      await Future<void>.delayed(Duration(milliseconds: 100));

      print(
        '[${DateTime.now().millisecondsSinceEpoch} test]: starting TailFile',
      );

      final emitted = <Uint8List>[];
      f.tail = TailFile(File(filePath));
      f.tail.stream.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 23);
      await Future<void>.delayed(Duration(milliseconds: 50));

      await f.writer.write('1234');
      await f.writer.flush();
      await f.writer.close();

      print(
        '[${DateTime.now().millisecondsSinceEpoch} test]: waiting writer exit',
      );
      await f.writer.quit();
      expect(await f.writer.exitCode, 0);

      // Delay for macos (sigh)
      await Future<void>.delayed(Duration(milliseconds: 200));

      expect(emitted, [Uint8List.fromList('1234'.codeUnits)]);
    });

    test("handles truncations", () async {
      final filePath = path.join(f.temp.path, 'truncations');
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.write('second line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <Uint8List>[];
      f.tail = TailFile(File(filePath));
      f.tail.stream.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 23);
      await Future<void>.delayed(Duration(milliseconds: 50));

      await f.writer.open(filePath, flag: 'truncate');
      await f.writer.write('1234');
      await f.writer.flush();
      await f.writer.close();
      await f.writer.quit();

      // Delay for macos (sigh)
      await Future<void>.delayed(Duration(milliseconds: 500));

      expect(emitted, [Uint8List.fromList('1234'.codeUnits)]);
      expect(await File(filePath).readAsString(), '1234');
    });

    test("from the beginning is possible", () async {
      final filePath = path.join(f.temp.path, 'beginning');
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.write('second line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <Uint8List>[];
      f.tail = TailFile(File(filePath), initialPosition: .start);
      f.tail.stream.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 23);
      await Future<void>.delayed(Duration(milliseconds: 50));

      await f.writer.open(filePath);
      await f.writer.write('1234');
      await f.writer.flush();
      await f.writer.close();
      await f.writer.quit();

      // Delay for macos (sigh)
      await Future<void>.delayed(Duration(milliseconds: 200));

      expect([
        for (final chunk in emitted) ...chunk,
      ], 'first line\nsecond line\n1234'.codeUnits);
    });

    test('can return strings (extension)', () async {
      final filePath = path.join(f.temp.path, 'strings');
      f.writer.logging = true;
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <String>[];
      f.tail = TailFile(File(filePath));
      f.tail.asStrings.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 11);
      await Future<void>.delayed(Duration(milliseconds: 50));

      await f.writer.open(filePath);
      await f.writer.write('1234\n5678');
      await f.writer.flush();
      await f.writer.close();
      await f.writer.quit();

      // Delay for macos (sigh)
      await Future<void>.delayed(Duration(milliseconds: 200));

      expect(emitted, ['1234\n5678']);
    });

    test('can return lines (extension)', () async {
      final filePath = path.join(f.temp.path, 'lines');
      await f.writer.open(filePath);
      await f.writer.write('first line\n');
      await f.writer.flush();
      await f.writer.close();

      final emitted = <String>[];
      f.tail = TailFile(File(filePath));
      f.tail.asLines.listen((data) => emitted.add(data));

      await waitForPosition(f.tail, 11);
      await f.writer.open(filePath);
      await Future<void>.delayed(Duration(milliseconds: 100));

      await f.writer.write('1234\n5678\n');
      await f.writer.flush();
      await f.writer.close();
      await f.writer.quit();

      // Delay for macos (sigh)
      await Future<void>.delayed(Duration(milliseconds: 200));

      expect(emitted, ['1234', '5678']);
    });

    test("handles events from the same directory", () async {
      final file1 = path.join(f.temp.path, 'file1');
      final file2 = path.join(f.temp.path, 'file2');

      // Initialize files
      await writeLineAndClose(f.writer, file1, 'initial');
      await writeLineAndClose(f.writer, file2, 'initial2');

      f.tail = TailFile(File(file1));
      final tail2 = TailFile(File(file2));

      final s1 = <String>[];
      final s2 = <String>[];

      f.tail.asLines.listen(s1.add);
      tail2.asLines.listen(s2.add);

      await waitForPosition(f.tail, 8);
      await waitForPosition(tail2, 9);
      await Future<void>.delayed(Duration(milliseconds: 50));

      // Write to file 2. tail should ignore, tail2 should see.
      await writeLineAndClose(f.writer, file1, 'l1f1');
      await writeLineAndClose(f.writer, file2, 'l1f2');

      await Future<void>.delayed(Duration(milliseconds: 200));
      await writeLineAndClose(f.writer, file1, 'l2f1');
      await writeLineAndClose(f.writer, file2, 'l2f2');

      await Future<void>.delayed(Duration(milliseconds: 200));

      await f.tail.close();
      await tail2.close();
      await f.writer.quit();

      expect(s1, ['l1f1', 'l2f1']);
      expect(s2, ['l1f2', 'l2f2']);
    });
  });
}
