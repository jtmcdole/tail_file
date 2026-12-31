import 'dart:convert';
import 'tailf.dart';

/// Converts a [TailFile] byte stream into UTF-8 strings.
extension TailString on TailFile {
  /// Decodes [stream] bytes as UTF-8 strings.
  Stream<String> get asStrings => utf8.decoder.bind(stream);
}

/// Splits a [TailFile] stream into UTF-8 lines.
extension TailLines on TailFile {
  /// Decodes [stream] bytes and splits them by line endings.
  Stream<String> get asLines => asStrings.transform(LineSplitter());
}
