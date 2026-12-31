// coverage:ignore-file

import 'dart:ffi';

import 'package:ffi/ffi.dart';

const _genericRead = 0x8000_0000;
const _fileShareAll = 0x0000_0007;
const _openExisting = 3;
const _fileAttributeNormal = 0x0000_0080;
const _fileBegin = 0;
const _formatMessageFlags = 0x0000_1200;

/// Win32 file-reading syscalls required by `Win32RandomAccessOpener`.
///
/// Each fallible call captures `GetLastError()` immediately after the native
/// syscall and returns `(result, errorCode)` so no Dart interface dispatch or
/// VM runtime transition can clobber `TEB->LastErrorValue`.
abstract interface class Win32Bindings {
  (int handle, int error) openReadSharedDelete(Pointer<Utf16> path);
  (bool ok, int error) getFileSize(int handle, Pointer<Int64> sizeOut);
  (bool ok, int error) setFilePointer(int handle, int offset);
  (bool ok, int error) readFile(
    int handle,
    Pointer<Uint8> buffer,
    int count,
    Pointer<Uint32> readOut,
  );
  (bool ok, int error) closeHandle(int handle);
  String formatMessage(int code, Pointer<Uint16> buffer, int bufferUnits);
}

typedef _CreateFileWNative =
    IntPtr Function(
      Pointer<Utf16>,
      Uint32,
      Uint32,
      Pointer<Void>,
      Uint32,
      Uint32,
      IntPtr,
    );
typedef _CreateFileWDart =
    int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int);

typedef _GetFileSizeExNative = Int32 Function(IntPtr, Pointer<Int64>);
typedef _GetFileSizeExDart = int Function(int, Pointer<Int64>);

typedef _SetFilePointerExNative =
    Int32 Function(IntPtr, Int64, Pointer<Int64>, Uint32);
typedef _SetFilePointerExDart = int Function(int, int, Pointer<Int64>, int);

typedef _ReadFileNative =
    Int32 Function(
      IntPtr,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint32>,
      Pointer<Void>,
    );
typedef _ReadFileDart =
    int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>);

typedef _CloseHandleNative = Int32 Function(IntPtr);
typedef _CloseHandleDart = int Function(int);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

typedef _FormatMessageWNative =
    Uint32 Function(
      Uint32,
      Pointer<Void>,
      Uint32,
      Uint32,
      Pointer<Uint16>,
      Uint32,
      Pointer<Void>,
    );
typedef _FormatMessageWDart =
    int Function(
      int,
      Pointer<Void>,
      int,
      int,
      Pointer<Uint16>,
      int,
      Pointer<Void>,
    );

/// Live `kernel32.dll` implementation of [Win32Bindings].
final class Kernel32Bindings implements Win32Bindings {
  final _CreateFileWDart _createFileW;
  final _GetFileSizeExDart _getFileSizeEx;
  final _SetFilePointerExDart _setFilePointerEx;
  final _ReadFileDart _readFile;
  final _CloseHandleDart _closeHandle;
  final _GetLastErrorDart _getLastError;
  final _FormatMessageWDart _formatMessageW;

  Kernel32Bindings._(
    this._createFileW,
    this._getFileSizeEx,
    this._setFilePointerEx,
    this._readFile,
    this._closeHandle,
    this._getLastError,
    this._formatMessageW,
  ) {
    // Resolve GetLastError eagerly so GetProcAddress never resets
    // TEB->LastErrorValue on the first failing Win32 call.
    _getLastError();
  }

  factory Kernel32Bindings() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    return Kernel32Bindings._(
      kernel32.lookupFunction<_CreateFileWNative, _CreateFileWDart>(
        'CreateFileW',
      ),
      kernel32.lookupFunction<_GetFileSizeExNative, _GetFileSizeExDart>(
        'GetFileSizeEx',
      ),
      kernel32.lookupFunction<_SetFilePointerExNative, _SetFilePointerExDart>(
        'SetFilePointerEx',
      ),
      kernel32.lookupFunction<_ReadFileNative, _ReadFileDart>('ReadFile'),
      kernel32.lookupFunction<_CloseHandleNative, _CloseHandleDart>(
        'CloseHandle',
      ),
      kernel32.lookupFunction<_GetLastErrorNative, _GetLastErrorDart>(
        'GetLastError',
        isLeaf: true,
      ),
      kernel32.lookupFunction<_FormatMessageWNative, _FormatMessageWDart>(
        'FormatMessageW',
      ),
    );
  }

  @override
  (int handle, int error) openReadSharedDelete(Pointer<Utf16> path) {
    final handle = _createFileW(
      path,
      _genericRead,
      _fileShareAll,
      nullptr,
      _openExisting,
      _fileAttributeNormal,
      0,
    );
    return (handle, _getLastError());
  }

  @override
  (bool ok, int error) getFileSize(int handle, Pointer<Int64> sizeOut) {
    final ok = _getFileSizeEx(handle, sizeOut) != 0;
    return (ok, _getLastError());
  }

  @override
  (bool ok, int error) setFilePointer(int handle, int offset) {
    final ok = _setFilePointerEx(handle, offset, nullptr, _fileBegin) != 0;
    return (ok, _getLastError());
  }

  @override
  (bool ok, int error) readFile(
    int handle,
    Pointer<Uint8> buffer,
    int count,
    Pointer<Uint32> readOut,
  ) {
    final ok = _readFile(handle, buffer, count, readOut, nullptr) != 0;
    return (ok, _getLastError());
  }

  @override
  (bool ok, int error) closeHandle(int handle) {
    final ok = _closeHandle(handle) != 0;
    return (ok, _getLastError());
  }

  @override
  String formatMessage(int code, Pointer<Uint16> buffer, int bufferUnits) {
    final len = _formatMessageW(
      _formatMessageFlags,
      nullptr,
      code,
      0,
      buffer,
      bufferUnits,
      nullptr,
    );
    if (len == 0) return '';
    return buffer.cast<Utf16>().toDartString(length: len).trim();
  }
}
