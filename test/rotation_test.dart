import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

import 'utils/test_helpers.dart';

void main() {
  _registerBasicRotationTests();
  _registerRotationRecoveryTests();
}

void _registerBasicRotationTests() {
  group('log rotation and path normalization', () {
    final f = TailFixture();

    Future<_LineCollector> startTailing(
      String filePath, {
      required int initialLength,
    }) async {
      f.tail = TailFile(File(filePath));
      final collector = _LineCollector(f.tail);
      await waitForPosition(f.tail, initialLength);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return collector;
    }

    // Live rename/delete of an open file requires POSIX sharing semantics;
    // dart:io's File.open on Windows omits FILE_SHARE_DELETE (errno 32).
    test('follows rotate-by-rename (tail -F)', testOn: '!windows', () async {
      final filePath = path.join(f.temp.path, 'rotate.log');
      final rotatedPath = path.join(f.temp.path, 'rotate.log.1');
      await writeLineAndClose(f.writer, filePath, 'initial');

      final collector = await startTailing(filePath, initialLength: 8);

      await writeLineAndClose(f.writer, filePath, 'before');
      await collector.waitForCount(1);

      await f.writer.rename(filePath, rotatedPath);
      await writeLineAndClose(f.writer, filePath, 'after rotate');
      await writeLineAndClose(f.writer, filePath, 'second line');
      await f.writer.quit();
      await collector.waitForCount(3);

      expect(collector.lines, ['before', 'after rotate', 'second line']);
    });

    test(
      'drains unread bytes on rotate before opening replacement',
      testOn: '!windows',
      () async {
        final filePath = path.join(f.temp.path, 'drain_rotate.log');
        final rotatedPath = path.join(f.temp.path, 'drain_rotate.log.1');
        final realFile = File(filePath);
        await realFile.writeAsString('init\n');
        final canonicalPath = realFile.resolveSymbolicLinksSync();

        final watcher = StreamController<FileSystemEvent>.broadcast();
        late final _LineCollector collector;

        await withInterceptedFile(
          filePath,
          fsWatch: (_, _, _) => watcher.stream,
          body: () async {
            f.tail = TailFile(File(filePath));
            collector = _LineCollector(f.tail);
            await waitForPosition(f.tail, 5);

            await realFile.writeAsString(
              'before-rotate\n',
              mode: FileMode.append,
            );
            await realFile.rename(rotatedPath);
            await realFile.writeAsString('after-rotate\n');

            // Deliver move + create without an intervening modify event.
            watcher.add(FileSystemMoveEvent(canonicalPath, false, rotatedPath));
            watcher.add(FileSystemCreateEvent(canonicalPath, false));
            await collector.waitForCount(2);
          },
        );

        await watcher.close();
        expect(collector.lines, ['before-rotate', 'after-rotate']);
      },
    );

    test('follows delete and recreate', testOn: '!windows', () async {
      final filePath = path.join(f.temp.path, 'recreate.log');
      await writeLineAndClose(f.writer, filePath, 'initial');

      final collector = await startTailing(filePath, initialLength: 8);

      await f.writer.delete(filePath);
      await waitForPosition(f.tail, 0);

      await writeLineAndClose(f.writer, filePath, 'recreated');
      await f.writer.quit();
      await collector.waitForCount(1);

      expect(collector.lines, ['recreated']);
    });

    test(
      'follows atomic replace via rename onto target',
      testOn: '!windows',
      () async {
        final filePath = path.join(f.temp.path, 'atomic.log');
        final tmpPath = path.join(f.temp.path, 'atomic.log.tmp');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final collector = await startTailing(filePath, initialLength: 8);

        await writeLineAndClose(f.writer, tmpPath, 'replaced atomically');
        await f.writer.rename(tmpPath, filePath);
        await collector.waitForCount(1);

        await writeLineAndClose(f.writer, filePath, 'after atomic');
        await f.writer.quit();
        await collector.waitForCount(2);

        expect(collector.lines, ['replaced atomically', 'after atomic']);
      },
    );

    test(
      'follows cross-directory rename onto target',
      testOn: '!windows',
      () async {
        final otherDir = await f.temp.createTemp('other-');
        final filePath = path.join(f.temp.path, 'cross.log');
        final incomingPath = path.join(otherDir.path, 'incoming.log');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final collector = await startTailing(filePath, initialLength: 8);

        await writeLineAndClose(f.writer, incomingPath, 'moved in');
        await f.writer.rename(incomingPath, filePath);
        await collector.waitForCount(1);

        await writeLineAndClose(f.writer, filePath, 'after move in');
        await f.writer.quit();
        await collector.waitForCount(2);

        expect(collector.lines, ['moved in', 'after move in']);
      },
    );

    test('handles relative and non-normalized file paths', () async {
      final filePath = path.join(f.temp.path, 'relative.log');
      await writeLineAndClose(f.writer, filePath, 'initial');

      final nonNormalized = path.join(
        path.relative(f.temp.path),
        '.',
        'relative.log',
      );
      final collector = await startTailing(nonNormalized, initialLength: 8);

      await writeLineAndClose(f.writer, filePath, 'from relative');
      await f.writer.quit();
      await collector.waitForCount(1);

      expect(collector.lines, ['from relative']);
    });

    test('follows symlinked target file in another directory', () async {
      final realDir = await f.temp.createTemp('real-');
      final linkDir = await f.temp.createTemp('link-');
      final realPath = path.join(realDir.path, 'app.log');
      final rotatedPath = path.join(realDir.path, 'app.log.1');
      final linkPath = path.join(linkDir.path, 'current.log');
      await writeLineAndClose(f.writer, realPath, 'initial');
      await Link(linkPath).create(realPath);

      final collector = await startTailing(linkPath, initialLength: 8);

      await writeLineAndClose(f.writer, realPath, 'via symlink');
      await collector.waitForCount(1);

      if (!Platform.isWindows) {
        await f.writer.rename(realPath, rotatedPath);
        await writeLineAndClose(f.writer, realPath, 'after target rotate');
        await collector.waitForCount(2);
      }
      await f.writer.quit();

      expect(
        collector.lines,
        Platform.isWindows
            ? ['via symlink']
            : ['via symlink', 'after target rotate'],
      );
    });
  });
}

void _registerRotationRecoveryTests() {
  group('rotation error handling and recovery', () {
    final f = TailFixture();

    test(
      'deleting the watched parent directory emits FileSystemException and closes',
      // On Windows, app.log inside watchedDir is opened via _wopen without
      // FILE_SHARE_DELETE, preventing recursive deletion while open (errno 32).
      testOn: '!windows',
      () async {
        final watchedDir = await f.temp.createTemp('watched-');
        final filePath = path.join(watchedDir.path, 'app.log');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final errors = <Object>[];
        final done = Completer<void>();
        f.tail = TailFile(File(filePath));
        f.tail.stream.listen(
          (_) {},
          onError: errors.add,
          onDone: done.complete,
        );
        await waitForPosition(f.tail, 8);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await watchedDir.delete(recursive: true);
        await done.future.timeout(const Duration(seconds: 2));

        expect(errors, [
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('watcher ended'),
          ),
        ]);
      },
    );

    test(
      'retries transient FileSystemException when reopening a replacement',
      () async {
        final filePath = path.join(f.temp.path, 'transient_reopen.log');
        final realFile = File(filePath);
        await realFile.writeAsString('init\n');
        final canonicalPath = realFile.resolveSymbolicLinksSync();

        final watcher = StreamController<FileSystemEvent>.broadcast();
        var openCalls = 0;
        late final _LineCollector collector;

        await withInterceptedFile(
          filePath,
          fsWatch: (_, _, _) => watcher.stream,
          wrapFile: (real) => InterceptFile(
            real,
            onOpen: (inner, mode) async {
              openCalls++;
              if (openCalls == 2) {
                throw PathAccessException(
                  inner.path,
                  const OSError('Permission denied', 13),
                  'Cannot open file',
                );
              }
              return inner.open(mode: mode);
            },
          ),
          body: () async {
            f.tail = TailFile(File(filePath));
            collector = _LineCollector(f.tail);
            await waitForPosition(f.tail, 5);

            watcher.add(FileSystemDeleteEvent(canonicalPath, false));
            await waitForPosition(f.tail, 0);

            await realFile.writeAsString('recovered\n');
            // Create triggers reopen #2 which fails transiently.
            watcher.add(FileSystemCreateEvent(canonicalPath, false));
            await Future<void>.delayed(const Duration(milliseconds: 50));
            // Subsequent modify retries reopen #3 and emits the line.
            watcher.add(FileSystemModifyEvent(canonicalPath, false, true));
            await collector.waitForCount(1);
          },
        );

        await watcher.close();
        expect(collector.errors, isEmpty);
        expect(collector.lines, ['recovered']);
      },
    );

    test(
      'ignores FileSystemException while draining a removed handle and recovers',
      () async {
        final filePath = path.join(f.temp.path, 'invalid_handle_delete.log');
        final realFile = File(filePath);
        await realFile.writeAsString('init\n');
        final canonicalPath = realFile.resolveSymbolicLinksSync();

        final watcher = StreamController<FileSystemEvent>.broadcast();
        var lengthCalls = 0;
        late final _LineCollector collector;

        await withInterceptedFile(
          filePath,
          fsWatch: (_, _, _) => watcher.stream,
          wrapFile: (real) => InterceptFile(
            real,
            onLengthBeforeReturn: () async {
              lengthCalls++;
              // Call 1: initial _position, call 2: initial _readAvailable,
              // call 3: _handleRemoved -> _readAvailable.
              if (lengthCalls == 3) {
                throw FileSystemException('Handle invalidated', real.path);
              }
            },
          ),
          body: () async {
            f.tail = TailFile(File(filePath));
            collector = _LineCollector(f.tail);
            await waitForPosition(f.tail, 5);

            watcher.add(FileSystemDeleteEvent(canonicalPath, false));
            await waitForPosition(f.tail, 0);

            await realFile.writeAsString('after-delete\n');
            watcher.add(FileSystemCreateEvent(canonicalPath, false));
            await collector.waitForCount(1);
          },
        );

        await watcher.close();
        expect(collector.errors, isEmpty);
        expect(collector.lines, ['after-delete']);
      },
    );

    test(
      'truncation concurrent delete recovers when file is recreated',
      testOn: '!windows',
      () async {
        final filePath = path.join(f.temp.path, 'trunc_delete_recover');
        await writeLineAndClose(
          f.writer,
          filePath,
          'a long initial line that shrinks',
        );

        f.tail = TailFile(
          File(filePath),
          truncatePosition: .start,
          onTruncate: (_, _) => File(filePath).deleteSync(),
        );
        final collector = _LineCollector(f.tail);
        await waitForPosition(f.tail, 33);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await f.writer.rewrite(filePath, 'short\n');
        await collector.waitForCount(1);
        await f.writer.close();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        await writeLineAndClose(f.writer, filePath, 'after rotate');
        await f.writer.quit();
        await collector.waitForCount(2);

        expect(collector.errors, isEmpty);
        expect(collector.lines, ['short', 'after rotate']);
      },
    );
  });
}

final class _LineCollector {
  final List<String> lines = [];
  final List<Object> errors = [];
  final List<({int count, Completer<void> completer})> _waiters = [];

  _LineCollector(TailFile tail) {
    tail.asLines.listen((line) {
      lines.add(line);
      _notify();
    }, onError: errors.add);
  }

  void _notify() {
    _waiters.removeWhere((waiter) {
      if (lines.length >= waiter.count) {
        waiter.completer.complete();
        return true;
      }
      return false;
    });
  }

  Future<void> waitForCount(int count) {
    if (lines.length >= count) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add((count: count, completer: completer));
    return completer.future.timeout(const Duration(seconds: 2));
  }
}
