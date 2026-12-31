import 'dart:io';
import 'dart:math';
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

/// Whether [openReader] still refers to the same underlying file as
/// [targetFile], comparing up to 256 prefix bytes when lengths match
/// [position].
Future<bool> isSameOpenFile(
  File targetFile,
  RandomAccessReader openReader,
  int position,
  RandomAccessOpener opener,
) async {
  try {
    final targetLength = await targetFile.length();
    final readerLength = await openReader.length();
    if (targetLength != readerLength || targetLength == 0) return false;
    if (readerLength != position) return true;
    return await _matchesPrefix(
      targetFile,
      openReader,
      position,
      opener,
      min(targetLength, 256),
    );
  } on FileSystemException {
    return false;
  }
}

Future<bool> _matchesPrefix(
  File targetFile,
  RandomAccessReader openReader,
  int position,
  RandomAccessOpener opener,
  int count,
) async {
  await openReader.setPosition(0);
  final Uint8List openHead;
  try {
    openHead = await openReader.read(count);
  } finally {
    await openReader.setPosition(position);
  }
  final targetReader = await opener.open(targetFile);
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
