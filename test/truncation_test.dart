import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

import 'utils/test_helpers.dart';

void main() {
  _registerTruncationTests();
  _registerTruncationRaceTests();
}

void _registerTruncationTests() {
  group('truncation handling', () {
    final f = TailFixture();

    test(
      'delivers bytes written in the same burst as a truncation without printing',
      () async {
        final filePath = path.join(f.temp.path, 'trunc_burst');
        await writeLineAndClose(
          f.writer,
          filePath,
          'a long initial line that will shrink',
        );

        final printed = <String>[];
        final emitted = <String>[];
        final truncations = <(int, int)>[];
        final received = Completer<void>();

        await runZoned(
          () async {
            f.tail = TailFile(
              File(filePath),
              onTruncate: (prev, len) => truncations.add((prev, len)),
            );
            f.tail.asStrings.listen((chunk) {
              emitted.add(chunk);
              if (!received.isCompleted) received.complete();
            });
            await waitForPosition(f.tail, 37);
            await Future<void>.delayed(const Duration(milliseconds: 50));

            await f.writer.rewrite(filePath, 'burst\n');
            await received.future.timeout(const Duration(seconds: 2));
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => printed.add(line),
          ),
        );

        await f.writer.close();
        await f.writer.quit();

        expect(emitted, ['burst\n']);
        expect(f.tail.position, 6);
        expect(truncations, [(37, 6)]);
        expect(printed, isEmpty);
      },
    );

    test(
      'TailPosition.end on truncate skips replaying front-trimmed logs',
      () async {
        final filePath = path.join(f.temp.path, 'fifo_trim');
        await writeLineAndClose(
          f.writer,
          filePath,
          'old line 1\nold line 2\nold line 3',
        ); // 33 bytes

        final emitted = <String>[];
        final truncations = <(int, int)>[];
        final truncated = Completer<void>();
        final afterTrim = Completer<void>();

        f.tail = TailFile(
          File(filePath),
          truncatePosition: .end,
          onTruncate: (prev, len) {
            truncations.add((prev, len));
            if (!truncated.isCompleted) truncated.complete();
          },
        );
        f.tail.asLines.listen((line) {
          emitted.add(line);
          if (line == 'after trim' && !afterTrim.isCompleted) {
            afterTrim.complete();
          }
        });
        await waitForPosition(f.tail, 33);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Trim front line in-place (26 bytes < 33 bytes).
        await f.writer.rewrite(filePath, 'old line 2\nold line 3\nnew\n');
        await truncated.future.timeout(const Duration(seconds: 2));
        await waitForPosition(f.tail, 26);

        expect(emitted, isEmpty);
        expect(f.tail.position, 26);
        expect(truncations, [(33, 26)]);

        // Subsequent appends after the trim are still emitted normally.
        await f.writer.close();
        await writeLineAndClose(f.writer, filePath, 'after trim');
        await f.writer.quit();
        await afterTrim.future.timeout(const Duration(seconds: 2));

        expect(emitted, ['after trim']);
        expect(f.tail.position, 37);
      },
    );

    test(
      'truncation seeks existing handle without reopening the file',
      () async {
        final filePath = path.join(f.temp.path, 'trunc_seek_in_place');
        await writeLineAndClose(
          f.writer,
          filePath,
          'a long initial line that shrinks',
        );

        var openCalls = 0;
        final emitted = <String>[];
        final errors = <Object>[];
        final received = Completer<void>();

        await withInterceptedFile(
          filePath,
          wrapFile: (real) => InterceptFile(
            real,
            onOpen: (inner, mode) {
              openCalls++;
              if (openCalls > 1) {
                throw PathNotFoundException(
                  inner.path,
                  const OSError('Should not reopen on truncation', 2),
                );
              }
              return inner.open(mode: mode);
            },
          ),
          body: () async {
            f.tail = TailFile(File(filePath), truncatePosition: .start);
            f.tail.asLines.listen((line) {
              emitted.add(line);
              if (!received.isCompleted) received.complete();
            }, onError: errors.add);
            await waitForPosition(f.tail, 33);
            await Future<void>.delayed(const Duration(milliseconds: 50));

            await f.writer.rewrite(filePath, 'short\n');
            await received.future.timeout(const Duration(seconds: 2));
          },
        );
        await f.writer.close();
        await f.writer.quit();

        expect(openCalls, 1);
        expect(errors, isEmpty);
        expect(emitted, ['short']);
      },
    );
  });
}

void _registerTruncationRaceTests() {
  group('truncation callbacks and close races', () {
    final f = TailFixture();

    test(
      'onTruncate and seek do not run after close() is called during raf.length()',
      () async {
        final filePath = path.join(f.temp.path, 'close_during_trunc');
        await writeLineAndClose(
          f.writer,
          filePath,
          'a long line before close race',
        );

        var lengthCalls = 0;
        final lengthStarted = Completer<void>();
        final releaseLength = Completer<void>();
        var truncateAfterClose = false;
        var setPosAfterClose = 0;
        var closeRequested = false;

        await withInterceptedFile(
          filePath,
          wrapFile: (real) => InterceptFile(
            real,
            onLengthBeforeReturn: () async {
              lengthCalls++;
              // Call 1: initial _position, call 2: initial _readAvailable,
              // call 3: _handleEvent modify check.
              if (lengthCalls == 3 && !lengthStarted.isCompleted) {
                lengthStarted.complete();
                await releaseLength.future;
              }
            },
            onSetPosition: () {
              if (closeRequested) setPosAfterClose++;
            },
          ),
          body: () async {
            f.tail = TailFile(
              File(filePath),
              onTruncate: (_, _) {
                if (closeRequested) truncateAfterClose = true;
              },
            );
            f.tail.stream.listen((_) {});
            await waitForPosition(f.tail, 30);
            await Future<void>.delayed(const Duration(milliseconds: 50));

            unawaited(f.writer.rewrite(filePath, 'hi\n'));
            await lengthStarted.future.timeout(const Duration(seconds: 2));

            closeRequested = true;
            final closeFuture = f.tail.close();
            releaseLength.complete();
            await closeFuture.timeout(const Duration(seconds: 2));
          },
        );

        await f.writer.close();
        await f.writer.quit();

        expect(truncateAfterClose, isFalse);
        expect(setPosAfterClose, 0);
      },
    );

    test('close() called inside onTruncate skips seek and reads', () async {
      final filePath = path.join(f.temp.path, 'close_in_on_truncate.log');
      final realFile = File(filePath);
      await realFile.writeAsString('a very long line that will shrink\n');
      final canonicalPath = realFile.resolveSymbolicLinksSync();

      final watcher = StreamController<FileSystemEvent>.broadcast();
      final emitted = <String>[];
      final truncated = Completer<void>();
      var setPosCalls = 0;

      await withInterceptedFile(
        filePath,
        fsWatch: (_, _, _) => watcher.stream,
        wrapFile: (real) =>
            InterceptFile(real, onSetPosition: () => setPosCalls++),
        body: () async {
          f.tail = TailFile(
            File(filePath),
            onTruncate: (_, _) {
              unawaited(f.tail.close());
              if (!truncated.isCompleted) truncated.complete();
            },
          );
          f.tail.asStrings.listen(emitted.add);
          await waitForPosition(f.tail, 34);
          final setPosBeforeTrunc = setPosCalls;

          await realFile.writeAsString('hi\n');
          watcher.add(FileSystemModifyEvent(canonicalPath, false, true));
          await truncated.future.timeout(const Duration(seconds: 2));
          await f.tail.close().timeout(const Duration(seconds: 2));

          expect(setPosCalls, setPosBeforeTrunc);
        },
      );

      await watcher.close();
      expect(emitted, isEmpty);
    });

    test('throwing inside onTruncate emits error and closes stream', () async {
      final filePath = path.join(f.temp.path, 'throw_in_on_truncate.log');
      final realFile = File(filePath);
      await realFile.writeAsString('a very long line that will shrink\n');
      final canonicalPath = realFile.resolveSymbolicLinksSync();

      final watcher = StreamController<FileSystemEvent>.broadcast();
      final errors = <Object>[];
      final done = Completer<void>();

      await withInterceptedFile(
        filePath,
        fsWatch: (_, _, _) => watcher.stream,
        body: () async {
          f.tail = TailFile(
            File(filePath),
            onTruncate: (_, _) => throw StateError('bad callback'),
          );
          f.tail.stream.listen(
            (_) {},
            onError: errors.add,
            onDone: done.complete,
          );
          await waitForPosition(f.tail, 34);

          await realFile.writeAsString('hi\n');
          watcher.add(FileSystemModifyEvent(canonicalPath, false, true));
          await done.future.timeout(const Duration(seconds: 2));
        },
      );

      await watcher.close();
      expect(errors, [
        isA<StateError>().having((e) => e.message, 'message', 'bad callback'),
      ]);
    });
  });
}
