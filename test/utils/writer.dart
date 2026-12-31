import 'dart:convert';
import 'dart:io';

void main() async {
  File? file;
  IOSink? sink;

  void sendStatus(String status) {
    stdout.writeln(json.encode({'status': status}));
  }

  sendStatus('ready');
  await for (final line
      in utf8.decoder.bind(stdin).transform(LineSplitter())) {
    if (json.decode(line) case final Map<String, Object?> cmd) {
      switch (cmd) {
        case {'cmd': 'open', 'data': final String filePath}:
          final opened = file = await File(filePath).create();
          sink = opened.openWrite(
              mode:
                  cmd['flag'] == 'truncate' ? FileMode.write : FileMode.append);
          sendStatus('opened file $opened');

        case {'cmd': 'close'}:
          await sink?.close();
          sink = null;
          sendStatus('closed sink');

        case {'cmd': 'flush'}:
          await sink?.flush();
          sendStatus('flushed sink');

        case {'cmd': 'delete', 'data': final String filePath}:
          final xFile = File(filePath);
          await xFile.delete();
          sendStatus('deleted $xFile');

        case {'cmd': 'sleep', 'data': final int ms}:
          final time = Duration(milliseconds: ms);
          await Future<void>.delayed(time);
          sendStatus('slept $time');

        case {'cmd': 'write64', 'data': final String encoded}:
          final currentFile = file;
          if (currentFile == null) throw 'must open a file first';
          final activeSink =
              sink ??= currentFile.openWrite(mode: FileMode.append);
          final data = base64Decode(encoded);
          activeSink.add(data);
          sendStatus('wrote(binary): $data');

        case {'cmd': 'quit'}:
          await sink?.close();
          sink = null;
          sendStatus('quitting');
          exit(0);

        default:
          sendStatus('command not found: $cmd');
      }
    }
  }
  await sink?.close();
}
