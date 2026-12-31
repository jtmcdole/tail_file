import 'dart:convert';
import 'dart:io';

void main() async {
  File? file;
  IOSink? sink;
  RandomAccessFile? raf;

  void sendStatus(String status) {
    stdout.writeln(json.encode({'status': status}));
  }

  Future<void> closeHandles() async {
    final currentSink = sink;
    sink = null;
    await currentSink?.close();

    final currentRaf = raf;
    raf = null;
    await currentRaf?.close();
  }

  sendStatus('ready');
  await for (final line in utf8.decoder.bind(stdin).transform(LineSplitter())) {
    if (json.decode(line) case final Map<String, Object?> cmd) {
      switch (cmd) {
        case {'cmd': 'open', 'data': final String filePath}:
          await closeHandles();
          final opened = file = await File(filePath).create();
          sink = opened.openWrite(
            mode: cmd['flag'] == 'truncate' ? FileMode.write : FileMode.append,
          );
          sendStatus('opened file $opened');

        case {'cmd': 'close'}:
          await closeHandles();
          sendStatus('closed sink');

        case {'cmd': 'flush'}:
          await sink?.flush();
          sendStatus('flushed sink');

        case {'cmd': 'delete', 'data': final String filePath}:
          final xFile = File(filePath);
          await xFile.delete();
          sendStatus('deleted $xFile');

        case {
          'cmd': 'rename',
          'from': final String fromPath,
          'to': final String toPath,
        }:
          final from = File(fromPath);
          await from.rename(toPath);
          sendStatus('renamed $from -> $toPath');

        case {'cmd': 'write64', 'data': final String encoded}:
          final currentFile = file;
          if (currentFile == null) throw 'must open a file first';
          final activeSink = sink ??= currentFile.openWrite(
            mode: FileMode.append,
          );
          final data = base64Decode(encoded);
          activeSink.add(data);
          sendStatus('wrote(binary): $data');

        case {
          'cmd': 'rewrite64',
          'file': final String filePath,
          'data': final String encoded,
        }:
          await closeHandles();
          final target = File(filePath);
          final data = base64Decode(encoded);
          raf = (await target.open(mode: FileMode.writeOnlyAppend))
            ..setPositionSync(0)
            ..writeFromSync(data)
            ..truncateSync(data.length)
            ..flushSync();
          sendStatus('rewrote(binary): $data');

        case {'cmd': 'quit'}:
          await closeHandles();
          sendStatus('quitting');
          exit(0);

        default:
          sendStatus('command not found: $cmd');
      }
    }
  }
  await closeHandles();
}
