import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

import 'utils/test_helpers.dart';

void main() {
  group('chunked reads and backpressure', () {
    final f = TailFixture(startWriter: false);

    test(
      'paused consumer bounds reading to a few chunks until resumed',
      () async {
        final filePath = path.join(f.temp.path, 'backpressure.bin');
        const totalBytes = 512 * 1024;
        final expected = Uint8List.fromList([
          for (var i = 0; i < totalBytes; i++) i & 0xff,
        ]);
        await File(filePath).writeAsBytes(expected);

        final firstChunk = Completer<void>();
        final allReceived = Completer<void>();
        final received = BytesBuilder(copy: false);
        var chunkCount = 0;

        f.tail = TailFile(File(filePath), initialPosition: .start);
        late final StreamSubscription<Uint8List> sub;
        sub = f.tail.stream.listen((chunk) {
          chunkCount++;
          received.add(chunk);
          if (chunkCount == 1) {
            sub.pause();
            firstChunk.complete();
          }
          if (received.length >= totalBytes && !allReceived.isCompleted) {
            allReceived.complete();
          }
        });

        await firstChunk.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(f.tail.position, lessThanOrEqualTo(2 * 64 * 1024));

        sub.resume();
        await allReceived.future.timeout(const Duration(seconds: 2));
        expect(chunkCount, greaterThan(1));
        expect(f.tail.position, totalBytes);
        expect(received.takeBytes(), expected);
      },
    );

    test(
      'close() while paused mid-read wakes reader and completes cleanly',
      () async {
        final filePath = path.join(f.temp.path, 'close_while_paused_read.bin');
        final data = Uint8List(512 * 1024);
        await File(filePath).writeAsBytes(data);

        final firstChunk = Completer<void>();
        final done = Completer<void>();
        f.tail = TailFile(File(filePath), initialPosition: .start);
        late final StreamSubscription<Uint8List> sub;
        sub = f.tail.stream.listen((_) {
          if (!firstChunk.isCompleted) {
            sub.pause();
            firstChunk.complete();
          }
        }, onDone: done.complete);

        await firstChunk.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await f.tail.close().timeout(const Duration(seconds: 2));
        sub.resume();
        await done.future.timeout(const Duration(seconds: 2));
        expect(f.tail.position, lessThan(data.length));
      },
    );
  });

  group('short read draining', () {
    final f = TailFixture();

    test(
      'drains all bytes when RandomAccessFile.read returns short reads',
      () async {
        final filePath = path.join(f.temp.path, 'short_read.log');
        await writeLineAndClose(f.writer, filePath, 'init');

        final done = Completer<void>();
        final received = StringBuffer();

        await withInterceptedFile(
          filePath,
          wrapFile: (real) => InterceptFile(real, maxBytesPerRead: 4),
          body: () async {
            f.tail = TailFile(File(filePath));
            f.tail.asStrings.listen((chunk) {
              received.write(chunk);
              if (received.length >= 'abcdefghij\n'.length &&
                  !done.isCompleted) {
                done.complete();
              }
            });
            await waitForPosition(f.tail, 5);
            await Future<void>.delayed(const Duration(milliseconds: 50));

            await f.writer.open(filePath);
            await f.writer.write('abcdefghij\n');
            await f.writer.flush();
            await f.writer.close();
            await done.future.timeout(const Duration(seconds: 2));
            await f.writer.quit();
          },
        );

        expect(received.toString(), 'abcdefghij\n');
        expect(f.tail.position, 16);
      },
    );
  });
}
