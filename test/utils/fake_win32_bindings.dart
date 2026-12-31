import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:tailf/src/win32_bindings.dart';

/// Binding factory that throws during worker startup.
Win32Bindings throwingWin32Bindings() =>
    throw StateError('Simulated init failure');

/// Binding factory that kills the worker isolate before sending its SendPort.
Win32Bindings exitBeforeReadyWin32Bindings() {
  Isolate.current.kill(priority: Isolate.immediate);
  throw StateError('Unreachable after isolate kill');
}

final class _FakeHandle {
  final Uint8List data;
  final String name;
  int position = 0;

  _FakeHandle(this.name, this.data);
}

/// In-memory [Win32Bindings] double that runs inside the worker isolate across
/// Linux, macOS, and Windows tests.
final class FakeWin32Bindings implements Win32Bindings {
  final _handles = <int, _FakeHandle>{};
  int _nextHandle = 100;

  @override
  (int handle, int error) openReadSharedDelete(Pointer<Utf16> path) {
    final name = path.toDartString();
    if (name.contains('missing')) return (-1, 2);
    if (name.contains('denied')) return (-1, 5);
    if (name.contains('zero_handle')) return (0, 6);
    final data = name.contains('large')
        ? Uint8List.fromList(List<int>.generate(100 * 1024, (i) => i & 0xff))
        : Uint8List.fromList(utf8.encode('hello world\n'));
    final handle = _nextHandle++;
    _handles[handle] = _FakeHandle(name, data);
    return (handle, 0);
  }

  @override
  (bool ok, int error) getFileSize(int handle, Pointer<Int64> sizeOut) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('len_fail')) return (false, 6);
    sizeOut.value = entry.data.length;
    return (true, 0);
  }

  @override
  (bool ok, int error) setFilePointer(int handle, int offset) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('pos_fail')) return (false, 87);
    entry.position = offset;
    return (true, 0);
  }

  @override
  (bool ok, int error) readFile(
    int handle,
    Pointer<Uint8> buffer,
    int count,
    Pointer<Uint32> readOut,
  ) {
    final entry = _handles[handle];
    if (entry == null || entry.name.contains('read_fail')) return (false, 5);
    if (entry.name.contains('throw_worker')) {
      throw StateError('Simulated worker command exception');
    }
    if (entry.name.contains('crash_worker')) {
      Isolate.current.kill(priority: Isolate.immediate);
    }
    final remaining = entry.data.length - entry.position;
    if (remaining <= 0) {
      readOut.value = 0;
      return (true, 0);
    }
    final toRead = min(count, remaining);
    buffer.asTypedList(toRead).setRange(0, toRead, entry.data, entry.position);
    entry.position += toRead;
    readOut.value = toRead;
    return (true, 0);
  }

  @override
  (bool ok, int error) closeHandle(int handle) {
    final entry = _handles.remove(handle);
    if (entry == null || entry.name.contains('close_fail')) return (false, 6);
    return (true, 0);
  }

  @override
  String formatMessage(int code, Pointer<Uint16> buffer, int bufferUnits) =>
      'Fake Win32 error $code';
}
