import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tailf/src/random_access_reader.dart';
import 'package:tailf/src/win32_file.dart';
import 'package:test/test.dart';

import 'utils/fake_win32_bindings.dart';
import 'utils/test_helpers.dart';

void main() {
  _registerPathAndErrorTests();
  _registerWorkerIsolateTests();
  _registerLiveOpenerContractTests();
}

void _registerPathAndErrorTests() {
  group('Win32 path and error helpers', () {
    test('toWin32ApiPath normalizes short, long, UNC, and verbatim paths', () {
      expect(
        toWin32ApiPath(r'\\?\C:\already\verbatim\..\kept'),
        r'\\?\C:\already\verbatim\..\kept',
      );
      expect(toWin32ApiPath(r'\\.\pipe\tailf'), r'\\.\pipe\tailf');
      expect(toWin32ApiPath('C:/logs/./app.log'), r'C:\logs\app.log');
      expect(
        toWin32ApiPath('//server/share/dir/../app.log'),
        r'\\server\share\app.log',
      );

      final seg = 'a' * 70;
      final longDrive = 'C:/$seg/$seg/$seg/$seg/app.log';
      expect(
        toWin32ApiPath(longDrive),
        '\\\\?\\C:\\$seg\\$seg\\$seg\\$seg\\app.log',
      );

      final longVerbatimSlashes = '//?/C:/$seg/$seg/$seg/$seg/app.log';
      expect(
        toWin32ApiPath(longVerbatimSlashes),
        '\\\\?\\C:\\$seg\\$seg\\$seg\\$seg\\app.log',
      );

      final longUnc = '//server/share/$seg/$seg/$seg/$seg/app.log';
      expect(
        toWin32ApiPath(longUnc),
        '\\\\?\\UNC\\server\\share\\$seg\\$seg\\$seg\\$seg\\app.log',
      );

      final longRelative = '$seg/$seg/$seg/$seg/app.log';
      expect(toWin32ApiPath(longRelative), '$seg\\$seg\\$seg\\$seg\\app.log');
    });

    test('win32ErrorToException maps Win32 codes and preserves path', () {
      const originalPath = r'C:\logs\app.log';
      for (final code in [2, 3]) {
        final err = win32ErrorToException('open', originalPath, code, 'nf');
        expect(err, isA<PathNotFoundException>());
        expect(err.path, originalPath);
        expect(err.osError?.errorCode, code);
      }
      for (final code in [5, 32, 33]) {
        final err = win32ErrorToException('open', originalPath, code, 'acc');
        expect(err, isA<PathAccessException>());
        expect(err.path, originalPath);
        expect(err.osError?.errorCode, code);
      }
      final other = win32ErrorToException('read', originalPath, 87, 'param');
      expect(other, isA<FileSystemException>());
      expect(other, isNot(isA<PathNotFoundException>()));
      expect(other, isNot(isA<PathAccessException>()));
      expect(other.osError?.errorCode, 87);
      expect(other.osError?.message, 'param');
    });
  });
}

void _registerWorkerIsolateTests() {
  group('Win32RandomAccessOpener worker isolate', () {
    test(
      'reads chunks, resizes buffer > 64 KB, handles EOF and bounds',
      () async {
        final opener = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        addTearDown(opener.dispose);

        final small = await opener.open(File('small.log'));
        expect(await small.length(), 12);
        final first = await small.read(5);
        final second = await small.read(7);
        expect(utf8.decode(first), 'hello');
        expect(utf8.decode(second), ' world\n');
        expect(await small.read(4), isEmpty);
        expect(await small.read(0), isEmpty);
        expect(() => small.read(-1), throwsRangeError);
        await small.setPosition(6);
        expect(utf8.decode(await small.read(5)), 'world');
        await small.close();
        await small.close();

        final large = await opener.open(File('large.log'));
        final expectedLen = 100 * 1024;
        expect(await large.length(), expectedLen);
        final bytes = await large.read(expectedLen);
        expect(bytes.length, expectedLen);
        expect(bytes.first, 0);
        expect(bytes.last, (expectedLen - 1) & 0xff);
        await large.close();
      },
    );

    test(
      'translates open, length, setPosition, read, and close errors',
      () async {
        final opener = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        addTearDown(opener.dispose);

        await expectLater(
          opener.open(File('missing.log')),
          throwsA(
            isA<PathNotFoundException>().having(
              (e) => e.path,
              'path',
              'missing.log',
            ),
          ),
        );
        await expectLater(
          opener.open(File('denied.log')),
          throwsA(isA<PathAccessException>()),
        );
        await expectLater(
          opener.open(File('zero_handle.log')),
          throwsA(isA<FileSystemException>()),
        );

        final lenFail = await opener.open(File('len_fail.log'));
        await expectLater(
          lenFail.length(),
          throwsA(isA<FileSystemException>()),
        );
        await lenFail.close();

        final posFail = await opener.open(File('pos_fail.log'));
        await expectLater(
          posFail.setPosition(10),
          throwsA(isA<FileSystemException>()),
        );
        await posFail.close();

        final readFail = await opener.open(File('read_fail.log'));
        await expectLater(
          readFail.read(8),
          throwsA(isA<PathAccessException>()),
        );
        await readFail.close();

        final closeFail = await opener.open(File('close_fail.log'));
        await expectLater(
          closeFail.close(),
          throwsA(isA<FileSystemException>()),
        );
      },
    );

    test('delegates custom File wrappers without spawning worker', () async {
      final temp = await Directory.current.createTemp('delete-me-win32-');
      addTearDown(() => temp.delete(recursive: true));
      final real = File(p.join(temp.path, 'wrapped.log'));
      await real.writeAsString('wrapped\n');

      var opened = false;
      final wrapped = InterceptFile(
        real,
        onOpen: (inner, mode) {
          opened = true;
          return inner.open(mode: mode);
        },
      );

      final opener = Win32RandomAccessOpener(
        createBindings: throwingWin32Bindings,
      );
      addTearDown(opener.dispose);

      final reader = await opener.open(wrapped);
      expect(opened, isTrue);
      expect(utf8.decode(await reader.read(8)), 'wrapped\n');
      await reader.close();
    });

    test(
      'handles dispose before open, leaked handles, and startup exit races',
      () async {
        final unused = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        await unused.dispose();
        await unused.dispose();
        await expectLater(
          unused.open(File('after_dispose.log')),
          throwsA(isA<FileSystemException>()),
        );

        final leaked = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        final reader = await leaked.open(File('small.log'));
        await leaked.dispose();
        await expectLater(reader.length(), throwsA(isA<FileSystemException>()));
        await reader.close();

        final racing = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        final openExpectation = expectLater(
          racing.open(File('small.log')),
          throwsA(isA<FileSystemException>()),
        );
        await racing.dispose();
        await openExpectation;

        final earlyExit = Win32RandomAccessOpener(
          createBindings: exitBeforeReadyWin32Bindings,
        );
        final exitOpenExpectation = expectLater(
          earlyExit.open(File('small.log')),
          throwsA(isA<FileSystemException>()),
        );
        await earlyExit.dispose();
        await exitOpenExpectation;
      },
    );

    test(
      'propagates worker startup, command exceptions, and exits cleanly',
      () async {
        final badStartup = Win32RandomAccessOpener(
          createBindings: throwingWin32Bindings,
        );
        await expectLater(
          badStartup.open(File('small.log')),
          throwsA(isA<StateError>()),
        );
        await badStartup.dispose();

        final throwing = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        final throwReader = await throwing.open(File('throw_worker.log'));
        await expectLater(throwReader.read(4), throwsA(isA<StateError>()));
        await throwReader.close();
        await throwing.dispose();

        final crashing = Win32RandomAccessOpener(
          createBindings: FakeWin32Bindings.new,
        );
        final reader = await crashing.open(File('crash_worker.log'));
        await expectLater(reader.read(4), throwsA(isA<StateError>()));
        await reader.close();
        await crashing.dispose();
      },
    );
  });
}

void _registerLiveOpenerContractTests() {
  group('createRandomAccessOpener live filesystem contract', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.current.createTemp('delete-me-opener-');
    });

    tearDown(() async {
      await temp.delete(recursive: true);
    });

    test('throws PathNotFoundException on missing file', () async {
      final opener = createRandomAccessOpener();
      addTearDown(opener.dispose);

      await expectLater(
        opener.open(File(p.join(temp.path, 'does_not_exist.log'))),
        throwsA(isA<PathNotFoundException>()),
      );
    });

    test('drains renamed handle and permits deleting an open file', () async {
      final opener = createRandomAccessOpener();
      addTearDown(opener.dispose);

      final filePath = p.join(temp.path, 'shared.log');
      final rotatedPath = p.join(temp.path, 'shared.log.1');
      final file = File(filePath);
      await file.writeAsString('part1-');

      final reader = await opener.open(file);
      expect(utf8.decode(await reader.read(6)), 'part1-');

      await file.writeAsString('part2', mode: .append);
      await file.rename(rotatedPath);
      expect(await reader.length(), 11);
      expect(utf8.decode(await reader.read(5)), 'part2');
      await reader.close();

      final deletablePath = p.join(temp.path, 'deletable.log');
      final deletable = File(deletablePath);
      await deletable.writeAsString('keep\n');
      final openForDelete = await opener.open(deletable);
      await deletable.delete();
      expect(utf8.decode(await openForDelete.read(5)), 'keep\n');
      await openForDelete.close();
    });

    test(
      'reads files with nested segments exceeding 260 total chars',
      () async {
        final opener = createRandomAccessOpener();
        addTearDown(opener.dispose);

        final seg = 'd' * 70;
        final deepDir = Directory(p.join(temp.path, seg, seg, seg, seg));
        await deepDir.create(recursive: true);
        final deepFile = File(p.join(deepDir.path, 'deep.log'));
        expect(deepFile.absolute.path.length, greaterThan(260));
        await deepFile.writeAsString('deep-content\n');

        final reader = await opener.open(deepFile);
        expect(await reader.length(), 13);
        expect(utf8.decode(await reader.read(13)), 'deep-content\n');
        await reader.close();
      },
    );

    test('watchParentForRemoval fires on delete and move', () async {
      final sub = await temp.createTemp('watch-me-');
      final deleted = Completer<void>();
      final subWatch = watchParentForRemoval(sub, () {
        if (!deleted.isCompleted) deleted.complete();
      });
      expect(subWatch, isNotNull);
      addTearDown(() async => subWatch?.cancel());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await sub.delete();
      await deleted.future.timeout(const Duration(seconds: 2));

      final movable = await temp.createTemp('move-me-');
      final moved = Completer<void>();
      final moveWatch = watchParentForRemoval(movable, () {
        if (!moved.isCompleted) moved.complete();
      });
      expect(moveWatch, isNotNull);
      addTearDown(() async => moveWatch?.cancel());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await movable.rename(p.join(temp.path, 'moved-away'));
      await moved.future.timeout(const Duration(seconds: 2));

      final rootDir = Directory(p.rootPrefix(temp.path));
      expect(watchParentForRemoval(rootDir, () {}), isNull);

      final missingParent = Directory(p.join(temp.path, 'no-such', 'child'));
      final missingSub = watchParentForRemoval(missingParent, () {});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await missingSub?.cancel();
    });

    test('isSameOpenFile distinguishes same-length replacements', () async {
      final opener = createRandomAccessOpener();
      addTearDown(opener.dispose);

      final filePath = p.join(temp.path, 'same_len.log');
      final rotatedPath = p.join(temp.path, 'same_len.log.1');
      final file = File(filePath);
      await file.writeAsString('aaaa-same-length-20\n');

      final reader = await opener.open(file);
      addTearDown(reader.close);
      expect(await isSameOpenFile(file, reader, 0, opener), isTrue);

      await reader.setPosition(20);
      expect(await isSameOpenFile(file, reader, 20, opener), isTrue);

      await file.rename(rotatedPath);
      await file.writeAsString('bbbb-same-length-20\n');
      expect(await isSameOpenFile(file, reader, 20, opener), isFalse);

      await file.delete();
      expect(await isSameOpenFile(file, reader, 20, opener), isFalse);
    });
  });
}
