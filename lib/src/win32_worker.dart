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
  final commands = ReceivePort();
  final state = _Win32WorkerState(createBindings());
  replyPort.send(commands.sendPort);

  commands.listen((Object? message) {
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

  _Win32WorkerState(this._bindings);

  (int, bool, Object?) _fail(int id, int code) => (
    id,
    false,
    (code, _bindings.formatMessage(code, _msgBuf, _formatMessageUnits)),
  );

  (int, bool, Object?) open(int id, String apiPath) {
    final pathPtr = apiPath.toNativeUtf16();
    final int handle;
    final int errorCode;
    try {
      handle = _bindings.openReadSharedDelete(pathPtr);
      errorCode = (handle == _invalidHandleValue || handle == 0)
          ? _bindings.lastError
          : 0;
    } finally {
      malloc.free(pathPtr);
    }
    if (handle == _invalidHandleValue || handle == 0) {
      return _fail(id, errorCode);
    }
    _openHandles.add(handle);
    return (id, true, handle);
  }

  (int, bool, Object?) length(int id, int handle) {
    if (!_bindings.getFileSize(handle, _sizeOut)) {
      return _fail(id, _bindings.lastError);
    }
    return (id, true, _sizeOut.value);
  }

  (int, bool, Object?) setPosition(int id, int handle, int offset) {
    if (!_bindings.setFilePointer(handle, offset)) {
      return _fail(id, _bindings.lastError);
    }
    return (id, true, null);
  }

  (int, bool, Object?) read(int id, int handle, int count) {
    if (count > _readBufCap) {
      final resized = malloc<Uint8>(count);
      malloc.free(_readBuf);
      _readBuf = resized;
      _readBufCap = count;
    }
    if (!_bindings.readFile(handle, _readBuf, count, _readOut)) {
      return _fail(id, _bindings.lastError);
    }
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
    if (!_bindings.closeHandle(handle)) {
      return _fail(id, _bindings.lastError);
    }
    return (id, true, null);
  }

  void disposeAll() {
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
