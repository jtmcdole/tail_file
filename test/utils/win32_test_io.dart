import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:tailf/src/win32_file.dart';

const _genericRead = 0x8000_0000;
const _genericReadWrite = 0xC000_0000;
const _deleteAndSynchronize = 0x0011_0000;
const _fileShareAll = 0x0000_0007;
const _openExisting = 3;
const _openAlways = 4;
const _fileAttributeNormal = 0x0000_0080;
const _openReparseAndBackup = 0x0220_0000;
const _fileBegin = 0;
const _fileEnd = 2;
const _fileRenameInfoEx = 22;
const _fileRenameReplacePosix = 0x0000_0003;
const _invalidHandleValue = -1;
const _errorSharingViolation = 32;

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

typedef _SetFilePointerExNative =
    Int32 Function(IntPtr, Int64, Pointer<Int64>, Uint32);
typedef _SetFilePointerExDart = int Function(int, int, Pointer<Int64>, int);

typedef _WriteFileNative =
    Int32 Function(
      IntPtr,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint32>,
      Pointer<Void>,
    );
typedef _WriteFileDart =
    int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>);

typedef _SetEndOfFileNative = Int32 Function(IntPtr);
typedef _SetEndOfFileDart = int Function(int);

typedef _FlushFileBuffersNative = Int32 Function(IntPtr);
typedef _FlushFileBuffersDart = int Function(int);

typedef _SetFileInformationByHandleNative =
    Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32);
typedef _SetFileInformationByHandleDart =
    int Function(int, int, Pointer<Void>, int);

typedef _CloseHandleNative = Int32 Function(IntPtr);
typedef _CloseHandleDart = int Function(int);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

final class _Win32TestKernel32 {
  final _CreateFileWDart _createFileW;
  final _SetFilePointerExDart _setFilePointerEx;
  final _WriteFileDart _writeFile;
  final _SetEndOfFileDart _setEndOfFile;
  final _FlushFileBuffersDart _flushFileBuffers;
  final _SetFileInformationByHandleDart _setFileInformationByHandle;
  final _CloseHandleDart _closeHandle;
  final _GetLastErrorDart _getLastError;

  _Win32TestKernel32._(
    this._createFileW,
    this._setFilePointerEx,
    this._writeFile,
    this._setEndOfFile,
    this._flushFileBuffers,
    this._setFileInformationByHandle,
    this._closeHandle,
    this._getLastError,
  ) {
    _getLastError();
  }

  factory _Win32TestKernel32() {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    return _Win32TestKernel32._(
      kernel32.lookupFunction<_CreateFileWNative, _CreateFileWDart>(
        'CreateFileW',
      ),
      kernel32.lookupFunction<_SetFilePointerExNative, _SetFilePointerExDart>(
        'SetFilePointerEx',
      ),
      kernel32.lookupFunction<_WriteFileNative, _WriteFileDart>('WriteFile'),
      kernel32.lookupFunction<_SetEndOfFileNative, _SetEndOfFileDart>(
        'SetEndOfFile',
      ),
      kernel32.lookupFunction<_FlushFileBuffersNative, _FlushFileBuffersDart>(
        'FlushFileBuffers',
      ),
      kernel32.lookupFunction<
        _SetFileInformationByHandleNative,
        _SetFileInformationByHandleDart
      >('SetFileInformationByHandle'),
      kernel32.lookupFunction<_CloseHandleNative, _CloseHandleDart>(
        'CloseHandle',
      ),
      kernel32.lookupFunction<_GetLastErrorNative, _GetLastErrorDart>(
        'GetLastError',
        isLeaf: true,
      ),
    );
  }

  (int handle, int error) createFile(
    Pointer<Utf16> path,
    int desiredAccess,
    int shareMode,
    int creationDisposition,
    int flagsAndAttributes,
  ) {
    final handle = _createFileW(
      path,
      desiredAccess,
      shareMode,
      nullptr,
      creationDisposition,
      flagsAndAttributes,
      0,
    );
    return (handle, _getLastError());
  }

  (bool ok, int error) setFilePointer(int handle, int offset, int moveMethod) {
    final ok = _setFilePointerEx(handle, offset, nullptr, moveMethod) != 0;
    return (ok, _getLastError());
  }

  (bool ok, int error) writeFile(
    int handle,
    Pointer<Uint8> buffer,
    int count,
    Pointer<Uint32> written,
  ) {
    final ok = _writeFile(handle, buffer, count, written, nullptr) != 0;
    return (ok, _getLastError());
  }

  (bool ok, int error) setEndOfFile(int handle) {
    final ok = _setEndOfFile(handle) != 0;
    return (ok, _getLastError());
  }

  (bool ok, int error) flushFileBuffers(int handle) {
    final ok = _flushFileBuffers(handle) != 0;
    return (ok, _getLastError());
  }

  (bool ok, int error) setFileInfo(
    int handle,
    int infoClass,
    Pointer<Void> info,
    int size,
  ) {
    final ok = _setFileInformationByHandle(handle, infoClass, info, size) != 0;
    return (ok, _getLastError());
  }

  void closeHandle(int handle) {
    _closeHandle(handle);
  }
}

_Win32TestKernel32? _cachedKernel32;
_Win32TestKernel32 get _k32 => _cachedKernel32 ??= _Win32TestKernel32();

/// Win32 file writer opened with `FILE_SHARE_READ | FILE_SHARE_WRITE |
/// FILE_SHARE_DELETE` so test subprocesses match native Windows daemons.
final class Win32SharedWriteHandle {
  final String _path;
  final int _handle;
  bool _closed = false;

  Win32SharedWriteHandle._(this._path, this._handle);

  factory Win32SharedWriteHandle.open(
    String filePath, {
    required bool truncate,
  }) {
    final apiPath = toWin32ApiPath(File(filePath).absolute.path);
    final pathPtr = apiPath.toNativeUtf16();
    final (int handle, int err) result;
    try {
      result = _k32.createFile(
        pathPtr,
        _genericReadWrite,
        _fileShareAll,
        _openAlways,
        _fileAttributeNormal,
      );
    } finally {
      malloc.free(pathPtr);
    }
    final (handle, err) = result;
    if (handle == _invalidHandleValue || handle == 0) {
      throw win32ErrorToException('Cannot open file', filePath, err);
    }

    final writer = Win32SharedWriteHandle._(filePath, handle);
    try {
      if (truncate) {
        writer._seek(0, _fileBegin);
        writer._truncateAtCursor();
      } else {
        writer._seek(0, _fileEnd);
      }
    } catch (_) {
      writer.close();
      rethrow;
    }
    return writer;
  }

  void write(List<int> bytes) {
    if (bytes.isEmpty) return;
    final buf = malloc<Uint8>(bytes.length);
    final written = calloc<Uint32>();
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      var offset = 0;
      while (offset < bytes.length) {
        final (ok, err) = _k32.writeFile(
          _handle,
          buf + offset,
          bytes.length - offset,
          written,
        );
        if (!ok) {
          throw win32ErrorToException('Cannot write to file', _path, err);
        }
        if (written.value == 0) {
          throw FileSystemException('Write made no progress', _path);
        }
        offset += written.value;
      }
    } finally {
      malloc.free(buf);
      calloc.free(written);
    }
  }

  void rewrite(List<int> bytes) {
    _seek(0, _fileBegin);
    write(bytes);
    _truncateAtCursor();
    flush();
  }

  void flush() {
    final (ok, err) = _k32.flushFileBuffers(_handle);
    if (!ok) {
      throw win32ErrorToException('Cannot flush file', _path, err);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _k32.closeHandle(_handle);
  }

  void _seek(int offset, int moveMethod) {
    final (ok, err) = _k32.setFilePointer(_handle, offset, moveMethod);
    if (!ok) {
      throw win32ErrorToException('Cannot set position in file', _path, err);
    }
  }

  void _truncateAtCursor() {
    final (ok, err) = _k32.setEndOfFile(_handle);
    if (!ok) {
      throw win32ErrorToException('Cannot truncate file', _path, err);
    }
  }
}

/// Whether [filePath] can be opened exclusively (`dwShareMode = 0`), proving no
/// process still holds an open handle to it.
bool canOpenExclusively(String filePath) {
  final apiPath = toWin32ApiPath(File(filePath).absolute.path);
  final pathPtr = apiPath.toNativeUtf16();
  final (int handle, int err) result;
  try {
    result = _k32.createFile(
      pathPtr,
      _genericRead,
      0,
      _openExisting,
      _fileAttributeNormal,
    );
  } finally {
    malloc.free(pathPtr);
  }
  final (handle, err) = result;
  if (handle != _invalidHandleValue && handle != 0) {
    _k32.closeHandle(handle);
    return true;
  }
  if (err == _errorSharingViolation) return false;
  throw win32ErrorToException('Cannot open file exclusively', filePath, err);
}

/// Renames [fromPath] onto [toPath] with `FileRenameInfoEx` and
/// `FILE_RENAME_FLAG_POSIX_SEMANTICS | FILE_RENAME_FLAG_REPLACE_IF_EXISTS`.
void win32PosixRename(String fromPath, String toPath) {
  final fromApi = toWin32ApiPath(File(fromPath).absolute.path);
  final toApi = toWin32ApiPath(File(toPath).absolute.path);

  final fromPtr = fromApi.toNativeUtf16();
  final (int handle, int openErr) opened;
  try {
    opened = _k32.createFile(
      fromPtr,
      _deleteAndSynchronize,
      _fileShareAll,
      _openExisting,
      _openReparseAndBackup,
    );
  } finally {
    malloc.free(fromPtr);
  }
  final (handle, openErr) = opened;
  if (handle == _invalidHandleValue || handle == 0) {
    throw win32ErrorToException(
      "Cannot rename file to '$toPath'",
      fromPath,
      openErr,
    );
  }

  final targetUnits = toApi.codeUnits;
  final ptrSize = sizeOf<IntPtr>();
  final fileNameOffset = ptrSize * 2 + 4;
  final minStructBytes = ptrSize == 8 ? 24 : 16;
  final totalBytes = max(
    minStructBytes,
    fileNameOffset + (targetUnits.length + 1) * 2,
  );
  final infoBuf = calloc<Uint8>(totalBytes);
  try {
    infoBuf.cast<Uint32>().value = _fileRenameReplacePosix;
    (infoBuf + ptrSize).cast<IntPtr>().value = 0;
    (infoBuf + ptrSize * 2).cast<Uint32>().value = targetUnits.length * 2;
    final nameView = (infoBuf + fileNameOffset).cast<Uint16>().asTypedList(
      targetUnits.length + 1,
    );
    nameView.setAll(0, targetUnits);
    nameView[targetUnits.length] = 0;

    final (ok, err) = _k32.setFileInfo(
      handle,
      _fileRenameInfoEx,
      infoBuf.cast<Void>(),
      totalBytes,
    );
    if (!ok) {
      throw win32ErrorToException(
        "Cannot rename file to '$toPath'",
        fromPath,
        err,
      );
    }
  } finally {
    calloc.free(infoBuf);
    _k32.closeHandle(handle);
  }
}
