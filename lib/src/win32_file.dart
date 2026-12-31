import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'random_access_reader.dart';
import 'win32_bindings.dart';
import 'win32_worker.dart';

const _maxLegacyPathLength = 248;
const _maxSingleReadBytes = 0x7fff_ffff;

/// Creates the platform-appropriate [RandomAccessOpener].
RandomAccessOpener createRandomAccessOpener() => Platform.isWindows
    ? Win32RandomAccessOpener()
    : const IoRandomAccessOpener();

/// Watches [watchDir]'s parent directory and invokes [onRemoved] if [watchDir]
/// is deleted or moved away.
StreamSubscription<FileSystemEvent>? watchParentForRemoval(
  Directory watchDir,
  void Function() onRemoved,
) {
  final parentPath = p.dirname(watchDir.path);
  if (p.equals(parentPath, watchDir.path)) return null;
  return Directory(parentPath)
      .watch(events: FileSystemEvent.delete | FileSystemEvent.move)
      .listen((event) {
        final removed = switch (event) {
          FileSystemDeleteEvent(:final path) ||
          FileSystemMoveEvent(:final path) => p.equals(path, watchDir.path),
          _ => false,
        };
        if (removed) onRemoved();
      }, onError: (_) {});
}

/// Converts [path] to a Win32 API path, adding `\\?\` for paths `>= 248` chars.
String toWin32ApiPath(String path) {
  if (path.startsWith(r'\\?\') || path.startsWith(r'\\.\')) return path;
  final normalized = p.windows.normalize(path.replaceAll('/', r'\'));
  if (normalized.startsWith(r'\\?\') || normalized.startsWith(r'\\.\')) {
    return normalized;
  }
  if (normalized.length < _maxLegacyPathLength) return normalized;
  if (normalized.startsWith(r'\\')) {
    return '\\\\?\\UNC\\${normalized.substring(2)}';
  }
  if (normalized.length >= 3 && normalized[1] == ':' && normalized[2] == r'\') {
    return '\\\\?\\$normalized';
  }
  return normalized;
}

/// Maps a Win32 error [code] to the matching `dart:io` [FileSystemException].
FileSystemException win32ErrorToException(
  String message,
  String path,
  int code, [
  String osMessage = '',
]) {
  final osError = OSError(osMessage, code);
  return switch (code) {
    2 || 3 => PathNotFoundException(path, osError, message),
    5 || 32 || 33 => PathAccessException(path, osError, message),
    _ => FileSystemException(message, path, osError),
  };
}

/// Opens native Windows files via `CreateFileW` with `FILE_SHARE_DELETE` on a
/// dedicated worker isolate, falling back to [File.open] for custom wrappers.
final class Win32RandomAccessOpener implements RandomAccessOpener {
  final Win32Bindings Function() _createBindings;

  Future<_WorkerSession>? _sessionFuture;
  _WorkerSession? _session;
  Future<void>? _disposeFuture;
  final _pending = <int, (Completer<(bool, Object?)>, String)>{};
  int _nextId = 0;
  int? _disposeRequestId;
  bool _disposing = false;

  Win32RandomAccessOpener({
    Win32Bindings Function() createBindings = Kernel32Bindings.new,
  }) : _createBindings = createBindings;

  @override
  Future<RandomAccessReader> open(File file) async {
    if (!isNativeIoFile(file)) {
      return IoRandomAccessReader(await file.open());
    }
    if (_disposing) {
      throw FileSystemException('Reader disposed', file.path);
    }

    final displayPath = file.path;
    final apiPath = toWin32ApiPath(file.absolute.path);
    final _WorkerSession session;
    try {
      session = await _ensureSession();
    } on _DisposedException {
      throw FileSystemException('Reader disposed', displayPath);
    }
    if (_disposing) {
      throw FileSystemException('Reader disposed', displayPath);
    }

    final handle = await _send<int>(
      session,
      (id) => (id, 'open', apiPath),
      op: 'Cannot open file',
      path: displayPath,
    );
    if (_disposing) {
      throw FileSystemException('Reader disposed', displayPath);
    }
    return Win32RandomAccessReader._(this, session, handle, displayPath);
  }

  @override
  Future<void> dispose() => _disposeFuture ??= _disposeImpl();

  Future<void> _disposeImpl() async {
    _disposing = true;
    final sessionFuture = _sessionFuture;
    if (sessionFuture == null) return;

    final _WorkerSession session;
    try {
      session = await sessionFuture;
    } catch (_) {
      return;
    }
    if (_session != session) return;

    final id = _nextId++;
    _disposeRequestId = id;
    final completer = Completer<(bool, Object?)>();
    _pending[id] = (completer, '');
    session.sendPort.send((id, 'dispose'));
    try {
      await completer.future;
    } finally {
      session.closePorts();
      _session = null;
    }
  }

  Future<_WorkerSession> _ensureSession() => _sessionFuture ??= _spawnSession();

  Future<_WorkerSession> _spawnSession() async {
    final replyPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final ready = Completer<SendPort>();

    replyPort.listen((Object? message) {
      if (message is SendPort && !ready.isCompleted) {
        ready.complete(message);
        return;
      }
      _handleReply(message);
    });
    errorPort.listen((Object? error) {
      _handleWorkerFailure(StateError('Win32 I/O worker error: $error'), ready);
    });
    exitPort.listen((Object? _) {
      _handleWorkerExit(ready);
    });

    try {
      await Isolate.spawn(
        win32WorkerMain,
        (replyPort.sendPort, _createBindings),
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        debugName: 'tailf-win32-io',
      );
      final sendPort = await ready.future;
      final session = _WorkerSession(
        sendPort: sendPort,
        replyPort: replyPort,
        errorPort: errorPort,
        exitPort: exitPort,
      );
      _session = session;
      return session;
    } catch (_) {
      replyPort.close();
      errorPort.close();
      exitPort.close();
      _sessionFuture = null;
      rethrow;
    }
  }

  Future<T> _send<T>(
    _WorkerSession session,
    Object Function(int id) buildRequest, {
    required String op,
    required String path,
  }) async {
    if (_disposing || _session != session) {
      throw FileSystemException('Reader disposed', path);
    }
    final id = _nextId++;
    final completer = Completer<(bool, Object?)>();
    _pending[id] = (completer, path);
    session.sendPort.send(buildRequest(id));

    final (ok, payload) = await completer.future;
    if (!ok) {
      final (code, osMessage) = payload as (int, String);
      throw win32ErrorToException(op, path, code, osMessage);
    }
    return payload as T;
  }

  void _handleReply(Object? message) {
    if (message case (final int id, final bool ok, final Object? payload)) {
      final entry = _pending.remove(id);
      if (entry != null && !entry.$1.isCompleted) {
        entry.$1.complete((ok, payload));
      }
    }
  }

  void _completeDisposePending() {
    final disposeId = _disposeRequestId;
    if (disposeId == null) return;
    final entry = _pending.remove(disposeId);
    if (entry != null && !entry.$1.isCompleted) {
      entry.$1.complete((true, null));
    }
  }

  void _handleWorkerFailure(Object error, Completer<SendPort> ready) {
    if (!ready.isCompleted) {
      ready.completeError(_disposing ? const _DisposedException() : error);
    }
    if (_disposing) {
      _completeDisposePending();
      _failPendingDisposed();
    } else {
      _failPending(error);
      _sessionFuture = null;
    }
    _session?.closePorts();
    _session = null;
  }

  void _handleWorkerExit(Completer<SendPort> ready) {
    if (_disposing) {
      if (!ready.isCompleted) {
        ready.completeError(const _DisposedException());
      }
      _completeDisposePending();
      _failPendingDisposed();
      _session?.closePorts();
      _session = null;
      return;
    }

    _handleWorkerFailure(
      StateError('Win32 I/O worker exited unexpectedly'),
      ready,
    );
  }

  void _failPending(Object error) {
    if (_pending.isEmpty) return;
    final entries = [..._pending.values];
    _pending.clear();
    for (final (completer, _) in entries) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
  }

  void _failPendingDisposed() {
    if (_pending.isEmpty) return;
    final entries = [..._pending.values];
    _pending.clear();
    for (final (completer, path) in entries) {
      if (!completer.isCompleted) {
        completer.completeError(FileSystemException('Reader disposed', path));
      }
    }
  }
}

/// [RandomAccessReader] backed by a Win32 `HANDLE` managed on a worker isolate.
final class Win32RandomAccessReader implements RandomAccessReader {
  final Win32RandomAccessOpener _opener;
  final _WorkerSession _session;
  final int _handle;
  final String _path;

  Future<void>? _closeFuture;

  Win32RandomAccessReader._(
    this._opener,
    this._session,
    this._handle,
    this._path,
  );

  @override
  Future<int> length() => _opener._send<int>(
    _session,
    (id) => (id, 'length', _handle),
    op: 'Cannot retrieve length of file',
    path: _path,
  );

  @override
  Future<void> setPosition(int position) => _opener._send<void>(
    _session,
    (id) => (id, 'setPosition', _handle, position),
    op: 'Cannot set position in file',
    path: _path,
  );

  @override
  Future<Uint8List> read(int count) async {
    if (count < 0) {
      throw RangeError.value(count, 'count', 'Must be non-negative');
    }
    if (count == 0) return Uint8List(0);

    final capped = min(count, _maxSingleReadBytes);
    final chunk = await _opener._send<TransferableTypedData?>(
      _session,
      (id) => (id, 'read', _handle, capped),
      op: 'Cannot read from file',
      path: _path,
    );
    if (chunk == null) return Uint8List(0);
    return chunk.materialize().asUint8List();
  }

  @override
  Future<void> close() => _closeFuture ??= _closeImpl();

  Future<void> _closeImpl() async {
    if (_opener._disposing || _opener._session != _session) return;
    await _opener._send<void>(
      _session,
      (id) => (id, 'close', _handle),
      op: 'Cannot close file',
      path: _path,
    );
  }
}

final class _DisposedException implements Exception {
  const _DisposedException();
}

final class _WorkerSession {
  final SendPort sendPort;
  final ReceivePort replyPort;
  final ReceivePort errorPort;
  final ReceivePort exitPort;

  _WorkerSession({
    required this.sendPort,
    required this.replyPort,
    required this.errorPort,
    required this.exitPort,
  });

  void closePorts() {
    replyPort.close();
    errorPort.close();
    exitPort.close();
  }
}
