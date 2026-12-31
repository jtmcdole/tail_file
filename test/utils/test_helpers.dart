import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path;
import 'package:tailf/tailf.dart';
import 'package:test/test.dart';

/// Per-test temp directory, optional [LoneWriter], and [TailFile] cleanup.
///
/// Construct inside a `group` body to register its `setUp` and `tearDown`.
final class TailFixture {
  late Directory temp;
  late LoneWriter writer;
  TailFile? _tail;

  TailFile get tail => _tail!;
  set tail(TailFile value) => _tail = value;

  TailFixture({bool startWriter = true, bool logging = false}) {
    setUp(() async {
      _tail = null;
      temp = await Directory.current.createTemp('delete-me-test-');
      if (startWriter) {
        writer = LoneWriter()..logging = logging;
        await writer.start();
      }
    });

    tearDown(() async {
      if (startWriter) {
        await writer.quit();
      }
      await _tail?.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await temp.delete(recursive: true);
    });
  }
}

/// External writer process used so filesystem events come from another process.
final class LoneWriter {
  bool logging = false;
  LoneWriter();

  Process? _process;

  final processLines = <String>[];

  Future<String> get nextLine async {
    if (_consumedLines < processLines.length) {
      return processLines[_consumedLines++];
    }
    if (_exited) {
      throw StateError('writer.dart already exited: $_stderr');
    }
    _nextLine = Completer<String>();
    return _nextLine.future;
  }

  int _consumedLines = 0;
  var _nextLine = Completer<String>();
  final _stderr = StringBuffer();
  bool _exited = false;

  Future<int> get exitCode => _process!.exitCode;
  int get pid => _process!.pid;

  Future<String> start() async {
    _process = await Process.start('dart', [
      path.join('test', 'utils', 'writer.dart'),
    ]);
    utf8.decoder.bind(_process!.stderr).listen(_stderr.write);
    utf8.decoder
        .bind(_process!.stdout)
        .transform(LineSplitter())
        .listen(
          (line) {
            if (line.isEmpty) return;
            processLines.add(line);
            if (!_nextLine.isCompleted) {
              _consumedLines++;
              _nextLine.complete(line);
            }
          },
          onDone: () {
            _exited = true;
            if (!_nextLine.isCompleted) {
              _nextLine.completeError(
                StateError('writer.dart exited unexpectedly: $_stderr'),
              );
            }
          },
        );
    return nextLine;
  }

  void _send(String data) {
    _process!.stdin.writeln(data);
  }

  Future<String> _logWriter(Future<String> future) async {
    final string = await future;
    if (logging) {
      final decode = json.decode(string) as Map<String, Object?>;
      print(
        '[${DateTime.now().millisecondsSinceEpoch} writer.dart]: ${decode['status']}',
      );
    }
    return string;
  }

  Future<String> open(String file, {String? flag}) {
    _send(json.encode({'cmd': 'open', 'data': file, 'flag': ?flag}));
    return _logWriter(nextLine);
  }

  Future<String> close() {
    _send(json.encode({'cmd': 'close'}));
    return _logWriter(nextLine);
  }

  Future<String> flush() {
    _send(json.encode({'cmd': 'flush'}));
    return _logWriter(nextLine);
  }

  Future<String> delete(String file) {
    _send(json.encode({'cmd': 'delete', 'data': file}));
    return _logWriter(nextLine);
  }

  Future<String> rename(String from, String to) {
    _send(json.encode({'cmd': 'rename', 'from': from, 'to': to}));
    return _logWriter(nextLine);
  }

  Future<String> write(String string) {
    _send(
      json.encode({
        'cmd': 'write64',
        'data': base64.encode(utf8.encode(string)),
      }),
    );
    return _logWriter(nextLine);
  }

  Future<String> rewrite(String file, String string) {
    _send(
      json.encode({
        'cmd': 'rewrite64',
        'file': file,
        'data': base64.encode(utf8.encode(string)),
      }),
    );
    return _logWriter(nextLine);
  }

  bool _hasQuit = false;

  Future<String> quit() async {
    if (_hasQuit || _exited) return 'already quit';
    _send(json.encode({'cmd': 'quit'}));
    _hasQuit = true;
    return _logWriter(nextLine);
  }
}

Future<void> writeLineAndClose(
  LoneWriter writer,
  String file,
  String line,
) async {
  await writer.open(file);
  await writer.write('$line\n');
  await writer.close();
}

Future<void> waitForPosition(TailFile tail, int expected) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (tail.position != expected) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Timed out waiting for position $expected');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _DefaultOverrides extends IOOverrides {}

/// Runs [body] with [targetPath] wrapped by [wrapFile] and/or custom [fsWatch].
Future<T> withInterceptedFile<T>(
  String targetPath, {
  File Function(File real)? wrapFile,
  Stream<FileSystemEvent> Function(String path, int events, bool recursive)?
  fsWatch,
  required Future<T> Function() body,
}) {
  final outer = IOOverrides.current ?? _DefaultOverrides();
  File Function(String)? createFile;
  if (wrapFile != null) {
    final targetFile = File(targetPath);
    final resolvedTarget = targetFile.existsSync()
        ? targetFile.resolveSymbolicLinksSync()
        : null;
    createFile = (filePath) {
      final real = IOOverrides.runWithIOOverrides(() => File(filePath), outer);
      if (path.equals(filePath, targetPath) ||
          (resolvedTarget != null && path.equals(filePath, resolvedTarget))) {
        return wrapFile(real);
      }
      return real;
    };
  }
  return IOOverrides.runZoned(body, fsWatch: fsWatch, createFile: createFile);
}

final class DelegateRaf implements RandomAccessFile {
  final RandomAccessFile _inner;
  final Future<void> Function()? onLengthBeforeReturn;
  final void Function()? onSetPosition;
  final int? maxBytesPerRead;

  DelegateRaf(
    this._inner, {
    this.onLengthBeforeReturn,
    this.onSetPosition,
    this.maxBytesPerRead,
  });

  @override
  Future<int> length() async {
    final len = await _inner.length();
    if (onLengthBeforeReturn != null) {
      await onLengthBeforeReturn!();
    }
    return len;
  }

  @override
  Future<RandomAccessFile> setPosition(int position) {
    onSetPosition?.call();
    return _inner.setPosition(position);
  }

  @override
  Future<Uint8List> read(int count) {
    final cap = maxBytesPerRead;
    final actual = (cap != null && count > cap) ? cap : count;
    return _inner.read(actual);
  }

  @override
  Future<void> close() => _inner.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class InterceptFile implements File {
  final File _inner;
  final Future<bool> Function()? onExists;
  final Future<RandomAccessFile> Function(File real, FileMode mode)? onOpen;
  final Future<void> Function()? onLengthBeforeReturn;
  final void Function()? onSetPosition;
  final int? maxBytesPerRead;

  InterceptFile(
    this._inner, {
    this.onExists,
    this.onOpen,
    this.onLengthBeforeReturn,
    this.onSetPosition,
    this.maxBytesPerRead,
  });

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final raf = onOpen != null
        ? await onOpen!(_inner, mode)
        : await _inner.open(mode: mode);
    if (onLengthBeforeReturn == null &&
        onSetPosition == null &&
        maxBytesPerRead == null) {
      return raf;
    }
    return DelegateRaf(
      raf,
      onLengthBeforeReturn: onLengthBeforeReturn,
      onSetPosition: onSetPosition,
      maxBytesPerRead: maxBytesPerRead,
    );
  }

  @override
  Future<bool> exists() => onExists != null ? onExists!() : _inner.exists();

  @override
  Future<int> length() => _inner.length();

  @override
  Future<String> resolveSymbolicLinks() => _inner.resolveSymbolicLinks();

  @override
  String get path => _inner.path;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
