import 'dart:convert';
import 'dart:io';

import 'win32_test_io.dart';

void main() async {
  final session = _WriterSession();
  _sendStatus('ready');
  await for (final line in utf8.decoder.bind(stdin).transform(LineSplitter())) {
    if (json.decode(line) case final Map<String, Object?> cmd) {
      await session.handle(cmd);
    }
  }
  await session.closeHandles();
}

void _sendStatus(String status) {
  stdout.writeln(json.encode({'status': status}));
}

final class _WriterSession {
  File? _file;
  IOSink? _sink;
  RandomAccessFile? _raf;
  Win32SharedWriteHandle? _winHandle;

  Future<void> handle(Map<String, Object?> cmd) async {
    switch (cmd) {
      case {'cmd': 'open', 'data': final String filePath}:
        await _open(filePath, truncate: cmd['flag'] == 'truncate');
      case {'cmd': 'close'}:
        await closeHandles();
        _sendStatus('closed sink');
      case {'cmd': 'flush'}:
        await _flush();
      case {'cmd': 'delete', 'data': final String filePath}:
        final xFile = File(filePath);
        await xFile.delete();
        _sendStatus('deleted $xFile');
      case {
        'cmd': 'rename',
        'from': final String fromPath,
        'to': final String toPath,
      }:
        await _rename(fromPath, toPath);
      case {'cmd': 'write64', 'data': final String encoded}:
        _write(base64Decode(encoded));
      case {
        'cmd': 'rewrite64',
        'file': final String filePath,
        'data': final String encoded,
      }:
        await _rewrite(filePath, base64Decode(encoded));
      case {'cmd': 'quit'}:
        await closeHandles();
        _sendStatus('quitting');
        exit(0);
      default:
        _sendStatus('command not found: $cmd');
    }
  }

  Future<void> closeHandles() async {
    final currentSink = _sink;
    _sink = null;
    await currentSink?.close();

    final currentRaf = _raf;
    _raf = null;
    await currentRaf?.close();

    final currentWin = _winHandle;
    _winHandle = null;
    currentWin?.close();
  }

  Future<void> _open(String filePath, {required bool truncate}) async {
    await closeHandles();
    final opened = _file = File(filePath);
    if (Platform.isWindows) {
      _winHandle = Win32SharedWriteHandle.open(filePath, truncate: truncate);
    } else {
      await opened.create();
      _sink = opened.openWrite(mode: truncate ? .write : .append);
    }
    _sendStatus('opened file $opened');
  }

  Future<void> _flush() async {
    if (Platform.isWindows) {
      _winHandle?.flush();
    } else {
      await _sink?.flush();
    }
    _sendStatus('flushed sink');
  }

  Future<void> _rename(String fromPath, String toPath) async {
    final from = File(fromPath);
    if (Platform.isWindows) {
      win32PosixRename(fromPath, toPath);
    } else {
      await from.rename(toPath);
    }
    _sendStatus('renamed $from -> $toPath');
  }

  void _write(List<int> data) {
    final currentFile = _file;
    if (currentFile == null) throw 'must open a file first';
    if (Platform.isWindows) {
      final active = _winHandle ??= Win32SharedWriteHandle.open(
        currentFile.path,
        truncate: false,
      );
      active.write(data);
    } else {
      final activeSink = _sink ??= currentFile.openWrite(mode: .append);
      activeSink.add(data);
    }
    _sendStatus('wrote(binary): $data');
  }

  Future<void> _rewrite(String filePath, List<int> data) async {
    await closeHandles();
    if (Platform.isWindows) {
      final handle = Win32SharedWriteHandle.open(filePath, truncate: false);
      _winHandle = handle;
      handle.rewrite(data);
    } else {
      final target = File(filePath);
      _raf = (await target.open(mode: .writeOnlyAppend))
        ..setPositionSync(0)
        ..writeFromSync(data)
        ..truncateSync(data.length)
        ..flushSync();
    }
    _sendStatus('rewrote(binary): $data');
  }
}
