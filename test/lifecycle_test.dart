import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

import 'utils/test_helpers.dart';

void main() {
  group('stream lifecycle', () {
    final f = TailFixture();

    test('close() does not hang when listener is paused', () async {
      final filePath = path.join(f.temp.path, 'paused_close');
      await writeLineAndClose(f.writer, filePath, 'initial');

      final watcher = StreamController<FileSystemEvent>.broadcast();
      final done = Completer<void>();

      await withInterceptedFile(
        filePath,
        fsWatch: (_, _, _) => watcher.stream,
        body: () async {
          f.tail = TailFile(File(filePath));
          final sub = f.tail.stream.listen((_) {}, onDone: done.complete);
          await waitForPosition(f.tail, 8);

          sub.pause();
          await f.tail.close().timeout(const Duration(seconds: 2));
          sub.resume();
          await done.future.timeout(const Duration(seconds: 2));
        },
      );
      await watcher.close();
    });

    test('close() does not deadlock when called inside await for', () async {
      final filePath = path.join(f.temp.path, 'await_for_close');
      await writeLineAndClose(f.writer, filePath, 'initial');

      f.tail = TailFile(File(filePath));
      final received = <String>[];
      final loopDone = () async {
        await for (final line in f.tail.asLines) {
          received.add(line);
          if (line == 'STOP') {
            await f.tail.close();
          }
        }
      }();

      await waitForPosition(f.tail, 8);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await writeLineAndClose(f.writer, filePath, 'STOP');
      await f.writer.quit();

      await loopDone.timeout(const Duration(seconds: 2));
      expect(received, ['STOP']);
    });

    test('close() completes when stream was never listened to', () async {
      final filePath = path.join(f.temp.path, 'unlistened_close');
      await writeLineAndClose(f.writer, filePath, 'initial');

      f.tail = TailFile(File(filePath));
      await f.tail.close().timeout(const Duration(seconds: 2));
    });

    test(
      'close() called synchronously before listen() prevents startup',
      () async {
        final filePath = path.join(f.temp.path, 'close_before_listen');
        await writeLineAndClose(f.writer, filePath, 'initial');

        f.tail = TailFile(File(filePath), initialPosition: .start);
        final closeFuture = f.tail.close();
        final done = Completer<void>();
        final emitted = <Uint8List>[];
        f.tail.stream.listen(emitted.add, onDone: done.complete);

        await closeFuture.timeout(const Duration(seconds: 2));
        await done.future.timeout(const Duration(seconds: 2));
        expect(emitted, isEmpty);
        expect(f.tail.position, 0);
      },
    );

    test('close() immediately after listen() aborts startup cleanly', () async {
      final filePath = path.join(f.temp.path, 'close_during_startup');
      await writeLineAndClose(f.writer, filePath, 'initial');

      final done = Completer<void>();
      f.tail = TailFile(File(filePath), initialPosition: .start);
      f.tail.stream.listen((_) {}, onDone: done.complete);
      await f.tail.close().timeout(const Duration(seconds: 2));
      await done.future.timeout(const Duration(seconds: 2));
    });

    test(
      'cancelling subscription cleans up without throwing on later writes',
      () async {
        final filePath = path.join(f.temp.path, 'cancel_cleanup');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final errors = <Object>[];
        final received = <Uint8List>[];
        await runZonedGuarded(() async {
          f.tail = TailFile(File(filePath));
          final sub = f.tail.stream.listen(received.add, onError: errors.add);
          await waitForPosition(f.tail, 8);

          await sub.cancel();
          await writeLineAndClose(f.writer, filePath, 'after cancel');
          await f.writer.quit();
        }, (error, _) => errors.add(error));

        expect(received, isEmpty);
        expect(errors, isEmpty);
      },
    );

    test(
      'accessing stream getter multiple times before listen only starts once',
      () async {
        final filePath = path.join(f.temp.path, 'double_stream_getter');
        await writeLineAndClose(f.writer, filePath, 'initial');

        f.tail = TailFile(File(filePath), initialPosition: .start);
        f.tail.stream;
        final s2 = f.tail.stream;
        expect(f.tail.position, 0);

        final firstChunk = Completer<String>();
        final received = <String>[];
        s2.listen((bytes) {
          final text = utf8.decode(bytes);
          received.add(text);
          if (!firstChunk.isCompleted) firstChunk.complete(text);
        });

        await firstChunk.future.timeout(const Duration(seconds: 2));
        expect(received, ['initial\n']);
      },
    );

    test(
      'watcher ending unexpectedly emits FileSystemException and closes stream',
      () async {
        final filePath = path.join(f.temp.path, 'watcher_done.log');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final watcher = StreamController<FileSystemEvent>.broadcast();
        final errors = <Object>[];
        final done = Completer<void>();

        await withInterceptedFile(
          filePath,
          fsWatch: (_, _, _) => watcher.stream,
          body: () async {
            f.tail = TailFile(File(filePath));
            f.tail.stream.listen(
              (_) {},
              onError: errors.add,
              onDone: done.complete,
            );
            await waitForPosition(f.tail, 8);

            await watcher.close();
            await done.future.timeout(const Duration(seconds: 2));
          },
        );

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
      'watcher error propagates to tail.stream and closes cleanly',
      () async {
        final filePath = path.join(f.temp.path, 'watcher_error.log');
        await writeLineAndClose(f.writer, filePath, 'initial');

        final watcher = StreamController<FileSystemEvent>.broadcast();
        final errors = <Object>[];
        final done = Completer<void>();

        await withInterceptedFile(
          filePath,
          fsWatch: (_, _, _) => watcher.stream,
          body: () async {
            f.tail = TailFile(File(filePath));
            f.tail.stream.listen(
              (_) {},
              onError: errors.add,
              onDone: done.complete,
            );
            await waitForPosition(f.tail, 8);

            watcher.addError(
              const FileSystemException('Simulated watch error'),
            );
            await done.future.timeout(const Duration(seconds: 2));
          },
        );
        await watcher.close();

        expect(errors, [
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            'Simulated watch error',
          ),
        ]);
      },
    );

    test(
      'startup FileSystemException from exists() emits on stream instead of leaking uncaught',
      () async {
        final targetPath = path.join(f.temp.path, 'exists_err.log');
        final streamErrors = <Object>[];
        final uncaughtErrors = <Object>[];
        final done = Completer<void>();

        await runZonedGuarded(() async {
          await withInterceptedFile(
            targetPath,
            wrapFile: (real) => InterceptFile(
              real,
              onExists: () => Future.error(
                FileSystemException('Simulated EACCES', real.path),
              ),
            ),
            body: () async {
              f.tail = TailFile(File(targetPath));
              f.tail.stream.listen(
                (_) {},
                onError: streamErrors.add,
                onDone: done.complete,
              );
              await done.future.timeout(const Duration(seconds: 2));
            },
          );
        }, (error, _) => uncaughtErrors.add(error));

        await f.tail.close().timeout(const Duration(seconds: 2));

        expect(uncaughtErrors, isEmpty);
        expect(streamErrors, [
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            'Simulated EACCES',
          ),
        ]);
      },
    );
  });
}
