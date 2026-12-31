import 'dart:io';

import 'src/watch_path.dart';

export 'src/extensions.dart';
export 'src/tailf.dart';

/// Record of file updates emitted by [WatchPath].
///
/// Includes the matched `file` and whether it `existed` before watching
/// started.
typedef FileEvent = ({File file, bool existed});

/// Watches a directory for matching files.
abstract class WatchPath {
  /// Creates a [WatchPath] watcher.
  factory WatchPath() => WatchPathBase();

  /// Watches [directory] for files matching [pattern].
  Stream<FileEvent> forPattern(Directory directory, RegExp pattern);
}
