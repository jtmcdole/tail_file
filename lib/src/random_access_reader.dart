import 'dart:io';
import 'dart:typed_data';

/// Minimal async file-reading contract used by `TailFile`.
abstract interface class RandomAccessReader {
  Future<int> length();
  Future<void> setPosition(int position);
  Future<Uint8List> read(int count);
  Future<void> close();
}

/// Factory and lifecycle owner for [RandomAccessReader] instances.
abstract interface class RandomAccessOpener {
  Future<RandomAccessReader> open(File file);
  Future<void> dispose();
}

final class _RootIOOverrides extends IOOverrides {}

final Type _nativeIoFileType = _RootIOOverrides().createFile('').runtimeType;

/// Whether [file] is a native `dart:io` file rather than a custom wrapper.
bool isNativeIoFile(File file) => file.runtimeType == _nativeIoFileType;

/// Default [RandomAccessOpener] delegating directly to [File.open].
final class IoRandomAccessOpener implements RandomAccessOpener {
  const IoRandomAccessOpener();

  @override
  Future<RandomAccessReader> open(File file) async =>
      IoRandomAccessReader(await file.open());

  @override
  Future<void> dispose() => Future<void>.value();
}

/// [RandomAccessReader] backed by a `dart:io` [RandomAccessFile].
final class IoRandomAccessReader implements RandomAccessReader {
  final RandomAccessFile _raf;

  IoRandomAccessReader(this._raf);

  @override
  Future<int> length() => _raf.length();

  @override
  Future<void> setPosition(int position) async {
    await _raf.setPosition(position);
  }

  @override
  Future<Uint8List> read(int count) => _raf.read(count);

  @override
  Future<void> close() => _raf.close();
}
