import 'dart:io';

import 'src/watch_path.dart';

export 'src/extensions.dart';
export 'src/tailf.dart';

/// Record of file updates from [WatchPath].
///
/// If the latest version of the file [existed] or not.
typedef FileEvent = ({File file, bool existed});

/// Watches for changes on a path
abstract class WatchPath {
  /// Watches for changes on a path
  factory WatchPath() => WatchPathBase();

  /// Watches the [directory] for changes to files matching [pattern].
  Stream<FileEvent> forPattern(Directory directory, RegExp pattern);
}
