import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'win32_bindings.dart';

const _initialReadBufferSize = 64 * 1024;
const _formatMessageUnits = 512;
const _invalidHandleValue = -1;

/// Worker isolate entrypoint executing blocking Win32 file calls off the
/// caller's event loop.
void win32WorkerMain((SendPort, Win32Bindings Function()) init) {
  final (replyPort, createBindings) = init;
  final state = _Win32WorkerState(createBindings());
  final commands = ReceivePort();
  replyPort.send(commands.sendPort);

  commands.listen((Object? message) {
    try {
      switch (message) {
        case (final int id, 'open', final String apiPath):
          replyPort.send(state.open(id, apiPath));
        case (final int id, 'length', final int handle):
          replyPort.send(state.length(id, handle));
        case (final int id, 'setPosition', final int handle, final int offset):
          replyPort.send(state.setPosition(id, handle, offset));
        case (final int id, 'read', final int handle, final int count):
          replyPort.send(state.read(id, handle, count));
        case (final int id, 'close', final int handle):
          replyPort.send(state.close(id, handle));
        case (final int id, 'dispose'):
          state.disposeAll();
          commands.close();
          replyPort.send((id, true, null));
      }
    } catch (_) {
      state.disposeAll();
      commands.close();
      rethrow;
    }
  });
}

final class _Win32WorkerState {
  final Win32Bindings _bindings;
  final Set<int> _openHandles = <int>{};
  Pointer<Uint8> _readBuf = malloc<Uint8>(_initialReadBufferSize);
  int _readBufCap = _initialReadBufferSize;
  final Pointer<Int64> _sizeOut = calloc<Int64>();
  final Pointer<Uint32> _readOut = calloc<Uint32>();
  final Pointer<Uint16> _msgBuf = calloc<Uint16>(_formatMessageUnits);
  bool _disposed = false;

  _Win32WorkerState(this._bindings);

  (int, bool, Object?) _fail(int id, int code) => (
    id,
    false,
    (code, _bindings.formatMessage(code, _msgBuf, _formatMessageUnits)),
  );

  (int, bool, Object?) open(int id, String apiPath) {
    final pathPtr = apiPath.toNativeUtf16();
    final (int handle, int errorCode) result;
    try {
      result = _bindings.openReadSharedDelete(pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
    final (handle, errorCode) = result;
    if (handle == _invalidHandleValue || handle == 0) {
      return _fail(id, errorCode);
    }
    _openHandles.add(handle);
    return (id, true, handle);
  }

  (int, bool, Object?) length(int id, int handle) {
    final (ok, errorCode) = _bindings.getFileSize(handle, _sizeOut);
    if (!ok) return _fail(id, errorCode);
    return (id, true, _sizeOut.value);
  }

  (int, bool, Object?) setPosition(int id, int handle, int offset) {
    final (ok, errorCode) = _bindings.setFilePointer(handle, offset);
    if (!ok) return _fail(id, errorCode);
    return (id, true, null);
  }

  (int, bool, Object?) read(int id, int handle, int count) {
    if (count > _readBufCap) {
      final resized = malloc<Uint8>(count);
      malloc.free(_readBuf);
      _readBuf = resized;
      _readBufCap = count;
    }
    final (ok, errorCode) = _bindings.readFile(
      handle,
      _readBuf,
      count,
      _readOut,
    );
    if (!ok) return _fail(id, errorCode);
    final bytesRead = _readOut.value;
    if (bytesRead == 0) return (id, true, null);
    return (
      id,
      true,
      TransferableTypedData.fromList([_readBuf.asTypedList(bytesRead)]),
    );
  }

  (int, bool, Object?) close(int id, int handle) {
    if (!_openHandles.remove(handle)) return (id, true, null);
    final (ok, errorCode) = _bindings.closeHandle(handle);
    if (!ok) return _fail(id, errorCode);
    return (id, true, null);
  }

  void disposeAll() {
    if (_disposed) return;
    _disposed = true;
    for (final handle in _openHandles) {
      _bindings.closeHandle(handle);
    }
    _openHandles.clear();
    malloc.free(_readBuf);
    calloc.free(_sizeOut);
    calloc.free(_readOut);
    calloc.free(_msgBuf);
  }
}
