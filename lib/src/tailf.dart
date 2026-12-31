import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'random_access_reader.dart';
import 'win32_file.dart';

/// Where [TailFile] positions its read cursor.
enum TailPosition {
  /// The beginning of the file (byte `0`).
  start,

  /// The current end of the file.
  end,
}

/// Callback invoked when [TailFile] detects that the tailed file shrunk from
/// [previousPosition] to [newLength].
///
/// If this callback throws, the error is forwarded to [TailFile.stream] and
/// tailing stops.
typedef TruncateCallback = void Function(int previousPosition, int newLength);

/// Read a stream of bytes from a file as it is written to.
abstract class TailFile {
  /// The current position in the tailed file.
  int get position;

  /// Sets up tailing of [file].
  ///
  /// [initialPosition] controls where reading starts: [TailPosition.end]
  /// (the default) tails only new writes, while [TailPosition.start] emits
  /// existing contents from byte `0` first.
  ///
  /// Symbolic links are resolved when tailing starts, and the resolved file's
  /// parent directory is watched so log rotations (rename and recreate, delete
  /// and recreate, or atomic rename onto the target) reopen and continue
  /// tailing from byte `0`. Re-pointing the symlink itself is not followed.
  /// On Windows, native `dart:io` files are opened with
  /// `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE`, allowing other
  /// processes to rename, delete, or replace the file using
  /// `FILE_RENAME_FLAG_POSIX_SEMANTICS` while [TailFile] holds it open.
  /// Transient [FileSystemException]s while reopening a rotated replacement
  /// are retried on subsequent events. Because `dart:io` does not expose file
  /// inodes, multiple rotations occurring within a single event-processing
  /// window may replay the newest replacement file.
  ///
  /// When the file shrinks in place below [position], [truncatePosition]
  /// controls whether reading restarts from byte `0` ([TailPosition.start],
  /// the default) or jumps to the new end of file ([TailPosition.end]). If
  /// provided, [onTruncate] is called with the previous position and new
  /// length whenever a truncation is detected.
  ///
  /// Truncation detection compares the file's current length against
  /// [position]; a truncate immediately followed by writes that grow the file
  /// past [position] before the modify event is processed will not be detected
  /// as a truncation.
  factory TailFile(
    File file, {
    TailPosition initialPosition = TailPosition.end,
    TailPosition truncatePosition = TailPosition.start,
    TruncateCallback? onTruncate,
  }) => _TailFile(
    file,
    initialPosition: initialPosition,
    truncatePosition: truncatePosition,
    onTruncate: onTruncate,
  );

  /// Stream of bytes as the file is written to.
  Stream<Uint8List> get stream;

  /// Stops tailing the file and cleans up any resources.
  Future<void> close();
}

final class _TailFile implements TailFile {
  static const _readChunkSize = 64 * 1024;

  final File file;
  final TailPosition initialPosition;
  final TailPosition truncatePosition;
  final TruncateCallback? onTruncate;
  final RandomAccessOpener _opener;

  late final String _targetPath;
  late final File _targetFile;

  late final StreamController<Uint8List> _controller =
      StreamController<Uint8List>(
        onListen: _onListen,
        onCancel: _stop,
        onResume: _wake,
      );

  StreamIterator<FileSystemEvent>? _events;
  StreamSubscription<FileSystemEvent>? _parentWatch;
  Future<void>? _cancelEventsFuture;
  Completer<void>? _resume;
  RandomAccessReader? _reader;
  Future<void>? _loopFuture;
  Future<void>? _stopFuture;
  bool _closed = false;

  @override
  int get position => _position;
  int _position = 0;

  _TailFile(
    this.file, {
    required this.initialPosition,
    required this.truncatePosition,
    required this.onTruncate,
    RandomAccessOpener? opener,
  }) : _opener = opener ?? createRandomAccessOpener();

  @override
  Stream<Uint8List> get stream => _controller.stream;

  void _onListen() {
    if (_closed) return;
    _loopFuture = _start();
  }

  @override
  Future<void> close() async {
    await _stop();
    if (!_controller.isClosed) {
      if (_controller.hasListener && !_controller.isPaused) {
        await _controller.close();
      } else {
        unawaited(_controller.close());
      }
    }
  }

  Future<void> _stop() => _stopFuture ??= _stopImpl();

  Future<void> _stopImpl() async {
    _closed = true;
    _wake();
    await _cancelEvents();
    await _loopFuture;
    await _opener.dispose();
  }

  void _wake() {
    final resume = _resume;
    _resume = null;
    resume?.complete();
  }

  Future<void> _waitIfPaused() async {
    while (_controller.isPaused && !_closed) {
      await (_resume ??= Completer<void>()).future;
    }
  }

  Future<void> _cancelEvents() {
    if (_events == null && _parentWatch == null) {
      return _cancelEventsFuture ?? Future<void>.value();
    }
    return _cancelEventsFuture ??= _cancelEventsImpl();
  }

  Future<void> _cancelEventsImpl() async {
    final events = _events;
    _events = null;
    final parentWatch = _parentWatch;
    _parentWatch = null;
    await events?.cancel();
    await parentWatch?.cancel();
  }

  // On Windows, dart:io's Directory.watch ignores ReadDirectoryChangesW's
  // 0-byte readClosed completion when the watched directory is deleted.
  void _watchParentForRemoval(Directory watchDir) {
    if (!Platform.isWindows) return;
    final parentPath = p.dirname(watchDir.path);
    if (p.equals(parentPath, watchDir.path)) return;
    try {
      _parentWatch = Directory(parentPath)
          .watch(events: FileSystemEvent.delete | FileSystemEvent.move)
          .listen((event) {
            final removed = switch (event) {
              FileSystemDeleteEvent(:final path) ||
              FileSystemMoveEvent(:final path) => p.equals(path, watchDir.path),
              _ => false,
            };
            if (removed) unawaited(_cancelEvents());
          }, onError: (_) {});
    } on FileSystemException {
      // Best-effort when the grandparent directory is not listable.
    }
  }

  Future<void> _closeFile() async {
    final reader = _reader;
    _reader = null;
    await reader?.close();
  }

  void _emit(Uint8List bytes) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(bytes);
    }
  }

  void _emitError(Object error, [StackTrace? stackTrace]) {
    if (!_closed && !_controller.isClosed) {
      _controller.addError(error, stackTrace);
      unawaited(_controller.close());
    }
  }

  bool _matchesTarget(String? eventPath) =>
      eventPath != null && p.equals(eventPath, _targetPath);

  Future<void> _readAvailable(RandomAccessReader reader) async {
    final length = await reader.length();
    var remaining = length - _position;
    while (remaining > 0 && !_closed) {
      await _waitIfPaused();
      if (_closed) return;
      final chunkSize = min(remaining, _readChunkSize);
      final bytes = await reader.read(chunkSize);
      if (_closed || bytes.isEmpty) return;
      _position += bytes.length;
      remaining -= bytes.length;
      _emit(bytes);
    }
  }

  Future<void> _reopenAndRead() async {
    if (_closed) return;
    _position = 0;
    final RandomAccessReader reader;
    try {
      reader = _reader = await _opener.open(_targetFile);
    } on FileSystemException {
      return;
    }
    if (_closed) return;
    await _readAvailable(reader);
  }

  Future<void> _handleRemoved() async {
    final reader = _reader;
    if (reader != null) {
      try {
        await _readAvailable(reader);
      } on FileSystemException {
        // Ignore read failures if the platform invalidated the removed handle.
      }
      await _closeFile();
    }
    _position = 0;
  }

  Future<void> _handleReplaced() async {
    await _closeFile();
    await _reopenAndRead();
  }

  Future<void> _handleCreated() async {
    final reader = _reader;
    // macOS FSEvents coalesces rename+recreate into Create and keeps the
    // Created flag set on subsequent writes to recently created files.
    if (reader != null && Platform.isMacOS && await _isSameOpenFile(reader)) {
      if (_closed) return;
      await _handleModify();
      return;
    }
    if (_closed) return;
    await _handleReplaced();
  }

  Future<bool> _isSameOpenFile(RandomAccessReader reader) async {
    try {
      final targetLength = await _targetFile.length();
      final readerLength = await reader.length();
      if (targetLength != readerLength || targetLength == 0) return false;
      if (readerLength != _position) return true;
      return await _matchesPrefix(reader, min(targetLength, 256));
    } on FileSystemException {
      return false;
    }
  }

  Future<bool> _matchesPrefix(RandomAccessReader reader, int count) async {
    await reader.setPosition(0);
    final Uint8List openHead;
    try {
      openHead = await reader.read(count);
    } finally {
      await reader.setPosition(_position);
    }
    final targetReader = await _opener.open(_targetFile);
    final Uint8List targetHead;
    try {
      targetHead = await targetReader.read(count);
    } finally {
      await targetReader.close();
    }
    if (openHead.length != targetHead.length) return false;
    for (var i = 0; i < openHead.length; i++) {
      if (openHead[i] != targetHead[i]) return false;
    }
    return true;
  }

  Future<void> _handleModify() async {
    final reader = _reader;
    if (reader == null) {
      await _reopenAndRead();
      return;
    }

    final length = await reader.length();
    if (_closed) return;
    if (length < _position) {
      onTruncate?.call(_position, length);
      if (_closed) return;
      _position = switch (truncatePosition) {
        .start => 0,
        .end => length,
      };
      await reader.setPosition(_position);
      if (_closed) return;
    }

    await _readAvailable(reader);
  }

  Future<void> _handleEvent(FileSystemEvent event) async {
    switch (event) {
      case FileSystemModifyEvent(:final path, :final contentChanged):
        if (!contentChanged || !_matchesTarget(path)) return;
        await _handleModify();
      case FileSystemDeleteEvent(:final path):
        if (!_matchesTarget(path)) return;
        await _handleRemoved();
      case FileSystemCreateEvent(:final path):
        if (!_matchesTarget(path)) return;
        await _handleCreated();
      case FileSystemMoveEvent(:final path, :final destination):
        if (_matchesTarget(destination)) {
          await _handleReplaced();
        } else if (_matchesTarget(path)) {
          await _handleRemoved();
        }
    }
  }

  Future<void> _start() async {
    (Object, StackTrace)? fatalError;
    try {
      if (!await file.exists()) {
        fatalError = (
          ArgumentError('file does not exist: ${file.path}'),
          StackTrace.current,
        );
        return;
      }
      if (_closed) return;

      _targetPath = p.normalize(await file.resolveSymbolicLinks());
      if (_closed) return;
      _targetFile = File(_targetPath);
      final watchDir = Directory(p.dirname(_targetPath));

      final reader = _reader = await _opener.open(_targetFile);
      if (_closed) return;

      switch (initialPosition) {
        case .start:
          _position = 0;
        case .end:
          _position = await reader.length();
          await reader.setPosition(_position);
      }
      if (_closed) return;

      // Watch the parent directory across all platforms so rotate-by-rename,
      // delete+recreate, and atomic replace events stay visible.
      final events = _events = StreamIterator(
        watchDir.watch(events: FileSystemEvent.all),
      );
      _watchParentForRemoval(watchDir);
      // Subscribe before the initial read so its events are buffered; ignore()
      // keeps an early watcher error from going unhandled if the read throws.
      final firstEvent = events.moveNext()..ignore();

      await _readAvailable(reader);
      if (_closed) return;

      var hasNext = await firstEvent;
      while (hasNext && !_closed) {
        await _handleEvent(events.current);
        hasNext = await events.moveNext();
      }
      if (!_closed) {
        fatalError = (
          FileSystemException(
            'Directory watcher ended unexpectedly',
            watchDir.path,
          ),
          StackTrace.current,
        );
      }
    } catch (e, s) {
      fatalError = (e, s);
    } finally {
      await _cancelEvents();
      await _closeFile();
      await _opener.dispose();
      if (fatalError case (final error, final stackTrace)) {
        _emitError(error, stackTrace);
      }
    }
  }
}
