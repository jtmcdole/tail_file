import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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

  late final StreamController<Uint8List> _controller =
      StreamController<Uint8List>(
        onListen: _onListen,
        onCancel: _stop,
        onResume: _wake,
      );

  StreamIterator<FileSystemEvent>? _events;
  Completer<void>? _resume;
  RandomAccessFile? _randomAccessFile;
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
  });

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

  Future<void> _cancelEvents() async {
    final events = _events;
    _events = null;
    await events?.cancel();
  }

  Future<void> _closeFile() async {
    final raf = _randomAccessFile;
    _randomAccessFile = null;
    await raf?.close();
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

  Future<void> _readAvailable(RandomAccessFile raf) async {
    final length = await raf.length();
    var remaining = length - _position;
    while (remaining > 0 && !_closed) {
      await _waitIfPaused();
      if (_closed) return;
      final chunkSize = min(remaining, _readChunkSize);
      final bytes = await raf.read(chunkSize);
      if (_closed || bytes.isEmpty) return;
      _position += bytes.length;
      remaining -= bytes.length;
      _emit(bytes);
    }
  }

  Future<void> _handleEvent(FileSystemEvent event) async {
    if (event is! FileSystemModifyEvent ||
        event.path != file.path ||
        !event.contentChanged) {
      // On Windows, we receive updates for all files in the folder.
      return;
    }

    final raf = _randomAccessFile;
    if (raf == null) return;

    final length = await raf.length();
    if (_closed) return;
    if (length < _position) {
      onTruncate?.call(_position, length);
      if (_closed) return;
      _position = switch (truncatePosition) {
        .start => 0,
        .end => length,
      };
      await raf.setPosition(_position);
      if (_closed) return;
    }

    await _readAvailable(raf);
  }

  Future<void> _start() async {
    try {
      if (!await file.exists()) {
        _emitError(ArgumentError('file does not exist: ${file.path}'));
        return;
      }
      if (_closed) return;

      final raf = _randomAccessFile = await file.open();
      if (_closed) return;

      switch (initialPosition) {
        case .start:
          _position = 0;
        case .end:
          _position = await raf.length();
          await raf.setPosition(_position);
      }
      if (_closed) return;

      final watchStream = Platform.isWindows
          ? file.parent.watch(events: FileSystemEvent.modify)
          : file.watch(events: FileSystemEvent.modify);
      final events = _events = StreamIterator(watchStream);
      // Subscribe before the initial read so its events are buffered; ignore()
      // keeps an early watcher error from going unhandled if the read throws.
      final firstEvent = events.moveNext()..ignore();

      await _readAvailable(raf);
      if (_closed) return;

      var hasNext = await firstEvent;
      while (hasNext && !_closed) {
        await _handleEvent(events.current);
        hasNext = await events.moveNext();
      }
      if (!_closed) {
        _emitError(
          FileSystemException('File watcher ended unexpectedly', file.path),
        );
      }
    } catch (e, s) {
      _emitError(e, s);
    } finally {
      await _cancelEvents();
      await _closeFile();
    }
  }
}
