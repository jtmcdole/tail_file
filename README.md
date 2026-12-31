# Tail File

Read from a growing file like `tail -F` in pure Dart, across Linux, macOS, and
Windows.

This package exists to parse structured log streams from long-running services.
It also includes `WatchPath` for watching a directory for new files matching a
pattern.

Run into a problem? File an issue or send a PR.

## Usage

### Bytes, strings, or lines

```dart
import 'dart:io';
import 'package:tailf/tailf.dart';

Future<void> main() async {
  final tail = TailFile(File('/var/log/syslog'));

  // Stream<Uint8List>: tail.stream
  // Stream<String>:    tail.asStrings
  // Stream<String>:    tail.asLines
  await for (final line in tail.asLines) {
    print(line);
  }
}
```

### Start position, truncation, and rotation

By default, `TailFile` starts at the end of the file (`TailPosition.end`) and
restarts from byte `0` (`TailPosition.start`) when the file shrinks in place.

Pass `initialPosition: .start` to emit existing contents first, or
`truncatePosition: .end` to skip replaying front-trimmed logs:

```dart
final tail = TailFile(
  File('/var/log/apcupsd.events'),
  initialPosition: .start,
  truncatePosition: .end,
  onTruncate: (previousPosition, newLength) {
    stderr.writeln('truncated from $previousPosition to $newLength bytes');
  },
);
```

`TailFile` watches the resolved file's parent directory so log rotations
(rename-and-recreate, delete-and-recreate, and atomic replacement) reopen and
continue from byte `0`. On Windows, native `dart:io` files are opened with
`FILE_SHARE_DELETE` on a worker isolate so external processes can rotate or
delete open log files. Call `await tail.close()` to stop tailing and release
resources.

### Watch a directory for matching files

```dart
final dir = Directory('/path/to/folder');
await for (final record in WatchPath().forPattern(dir, RegExp(r'file-.*'))) {
  print('matched ${record.file.path} (existed: ${record.existed})');
}
```

## Command-line tool

```sh
dart pub global activate tailf
tailf -t -f /var/log/syslog
```

Flags:

- `-t`, `--debug-time`: prefix each line with an ISO-8601 timestamp.
- `-f`, `--debug-file`: prefix each line with the file basename.

## Migrating from 1.x to 2.0

Replace the `seekToEnd` boolean with `initialPosition`:

- `TailFile(file, seekToEnd: true)` -> `TailFile(file)` or
  `TailFile(file, initialPosition: .end)`
- `TailFile(file, seekToEnd: false)` -> `TailFile(file, initialPosition: .start)`

## Testing

Tested on Linux, Windows, and macOS:

```sh
dart test
```
