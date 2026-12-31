import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:tailf/src/win32_bindings.dart';
import 'package:tailf/src/win32_file.dart';
import 'package:test/test.dart';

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
          createBindings: _FakeWin32Bindings.new,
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
          createBindings: _FakeWin32Bindings.new,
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

      final opener = Win32RandomAccessOpener(createBindings: _throwingBindings);
      addTearDown(opener.dispose);

      final reader = await opener.open(wrapped);
      expect(opened, isTrue);
      expect(utf8.decode(await reader.read(8)), 'wrapped\n');
      await reader.close();
    });

    test(
      'handles dispose before open, leaked handles, and open races',
      () async {
        final unused = Win32RandomAccessOpener(
          createBindings: _FakeWin32Bindings.new,
        );
        await unused.dispose();
        await unused.dispose();
        await expectLater(
          unused.open(File('after_dispose.log')),
          throwsA(isA<FileSystemException>()),
        );

        final leaked = Win32RandomAccessOpener(
          createBindings: _FakeWin32Bindings.new,
        );
        final reader = await leaked.open(File('small.log'));
        await leaked.dispose();
        await expectLater(reader.length(), throwsA(isA<FileSystemException>()));
        // Closing a reader after opener disposal is an idempotent no-op.
        await reader.close();

        final racing = Win32RandomAccessOpener(
          createBindings: _FakeWin32Bindings.new,
        );
        final openExpectation = expectLater(
          racing.open(File('small.log')),
          throwsA(isA<FileSystemException>()),
        );
        await racing.dispose();
        await openExpectation;
      },
    );

    test('propagates worker startup errors and unexpected exits', () async {
      final badStartup = Win32RandomAccessOpener(
        createBindings: _throwingBindings,
      );
      await expectLater(
        badStartup.open(File('small.log')),
        throwsA(isA<StateError>()),
      );
      await badStartup.dispose();

      final crashing = Win32RandomAccessOpener(
        createBindings: _FakeWin32Bindings.new,
      );
      final reader = await crashing.open(File('crash_worker.log'));
      await expectLater(reader.read(4), throwsA(isA<StateError>()));
      await crashing.dispose();
    });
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

      await file.writeAsString('part2', mode: FileMode.append);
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
  });
}

Win32Bindings _throwingBindings() => throw StateError('Simulated init failure');

final class _FakeHandle {
  final Uint8List data;
  final String name;
  int position = 0;

  _FakeHandle(this.name, this.data);
}

final class _FakeWin32Bindings implements Win32Bindings {
  final _handles = <int, _FakeHandle>{};
  int _nextHandle = 100;
  int _lastError = 0;

  @override
  int openReadSharedDelete(Pointer<Utf16> path) {
    final name = path.toDartString();
    if (name.contains('missing')) {
      _lastError = 2;
      return -1;
    }
    if (name.contains('denied')) {
      _lastError = 5;
      return -1;
    }
    if (name.contains('zero_handle')) {
      _lastError = 6;
      return 0;
    }
    final data = name.contains('large')
        ? Uint8List.fromList(List<int>.generate(100 * 1024, (i) => i & 0xff))
        : Uint8List.fromList(utf8.encode('hello world\n'));
    final handle = _nextHandle++;
    _handles[handle] = _FakeHandle(name, data);
    return handle;
  }

  @override
  bool getFileSize(int handle, Pointer<Int64> sizeOut) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('len_fail')) {
      _lastError = 6;
      return false;
    }
    sizeOut.value = entry.data.length;
    return true;
  }

  @override
  bool setFilePointer(int handle, int offset) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('pos_fail')) {
      _lastError = 87;
      return false;
    }
    entry.position = offset;
    return true;
  }

  @override
  bool readFile(
    int handle,
    Pointer<Uint8> buffer,
    int count,
    Pointer<Uint32> readOut,
  ) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('read_fail')) {
      _lastError = 5;
      return false;
    }
    if (entry.name.contains('crash_worker')) {
      Isolate.current.kill(priority: Isolate.immediate);
    }
    final remaining = entry.data.length - entry.position;
    if (remaining <= 0) {
      readOut.value = 0;
      return true;
    }
    final toRead = min(count, remaining);
    buffer.asTypedList(toRead).setRange(0, toRead, entry.data, entry.position);
    entry.position += toRead;
    readOut.value = toRead;
    return true;
  }

  @override
  bool closeHandle(int handle) {
    final entry = _handles.remove(handle);
    if (entry == null || entry.name.contains('close_fail')) {
      _lastError = 6;
      return false;
    }
    return true;
  }

  @override
  int get lastError => _lastError;

  @override
  String formatMessage(int code, Pointer<Uint16> buffer, int bufferUnits) =>
      'Fake Win32 error $code';
}
