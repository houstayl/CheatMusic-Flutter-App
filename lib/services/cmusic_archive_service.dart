import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import '../models/cmusic_models.dart';

/// Live open `.cmusic` ZIP session allowing fast lazy page-image extraction
/// via a file-backed stream without pinning all PNGs in RAM.
class CmusicArchiveSession {
  static int _tmpCounter = 0;

  final String filePath;
  final CmusicDocument document;
  InputFileStream _inputStream;
  Archive _archive;
  Map<String, ArchiveFile> _entriesByName;
  bool _closed = false;

  CmusicArchiveSession._(
    this.filePath,
    this.document,
    this._inputStream,
    this._archive,
  ) : _entriesByName = {for (final f in _archive.files) f.name: f};

  /// Load `annotations.json` and index ZIP entries lazily from disk without
  /// loading page PNG bytes into memory.
  static Future<CmusicArchiveSession> open(String filePath) async {
    final jsonStr = await Isolate.run(() {
      final input = InputFileStream(filePath);
      try {
        final archive = ZipDecoder().decodeStream(input);
        final annEntry = archive.findFile('annotations.json');
        if (annEntry == null || !annEntry.isFile) {
          throw const FormatException('Invalid .cmusic file: missing annotations.json');
        }
        final out = OutputMemoryStream();
        annEntry.writeContent(out, freeMemory: true);
        return utf8.decode(out.getBytes());
      } finally {
        input.closeSync();
      }
    });

    final jsonMap = jsonDecode(jsonStr) as Map<String, dynamic>;
    final doc = CmusicDocument.fromJson(jsonMap, filePath);
    if (doc.fileName.isEmpty) {
      doc.fileName = p.basenameWithoutExtension(filePath);
    }

    final input = InputFileStream(filePath);
    try {
      final archive = ZipDecoder().decodeStream(input);
      return CmusicArchiveSession._(filePath, doc, input, archive);
    } catch (_) {
      input.closeSync();
      rethrow;
    }
  }

  /// Close the underlying file stream when the reader screen exits.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _inputStream.close();
  }

  /// Synchronously close the underlying file stream.
  void closeSync() {
    if (_closed) return;
    _closed = true;
    _inputStream.closeSync();
  }

  Uint8List? _readEntryUncached(String entryName) {
    if (_closed) return null;
    final entry = _entriesByName[entryName];
    if (entry == null || !entry.isFile) return null;
    final out = OutputMemoryStream();
    entry.writeContent(out, freeMemory: true);
    return out.getBytes();
  }

  /// Return raw PNG bytes for page [pageIndex] (`images/page_<i>.png`).
  Uint8List? readPageImageBytes(int pageIndex) {
    if (pageIndex < 0 || pageIndex >= document.pages.length) return null;
    final entryName = document.pages[pageIndex].imageEntry ?? 'images/page_$pageIndex.png';
    return _readEntryUncached(entryName);
  }

  /// Return raw B&W PNG bytes for page [pageIndex] (`bw/page_<i>.png`).
  Uint8List? readPageBwBytes(int pageIndex) {
    if (pageIndex < 0 || pageIndex >= document.pages.length) return null;
    final entryName = document.pages[pageIndex].bwImageEntry ?? 'bw/page_$pageIndex.png';
    return _readEntryUncached(entryName);
  }

  /// Fast lossless save off the UI isolate: rewrites only `annotations.json`
  /// (DEFLATED) and streams all other entries (STORED for files, preserved
  /// directory entries) to a unique temp file before atomic rename.
  Future<void> save({String? targetPath}) async {
    final outPath = targetPath ?? filePath;
    final jsonBytes = Uint8List.fromList(utf8.encode(jsonEncode(document.toJson())));
    final uniqueSuffix = '${DateTime.now().microsecondsSinceEpoch}_${++_tmpCounter}';
    final tmpPath = '$outPath.$uniqueSuffix.tmp';
    final srcPath = filePath;

    try {
      await Isolate.run(() {
        final inStream = InputFileStream(srcPath);
        final outStream = OutputFileStream(tmpPath);
        try {
          final srcArchive = ZipDecoder().decodeStream(inStream);
          final encoder = ZipEncoder(streamed: true);
          encoder.startEncode(outStream);

          final annFile = ArchiveFile.bytes('annotations.json', jsonBytes);
          encoder.add(annFile);

          for (final entry in srcArchive.files) {
            if (entry.name == 'annotations.json') continue;
            if (!entry.isFile) {
              encoder.add(ArchiveFile.directory(entry.name));
              continue;
            }
            final mem = OutputMemoryStream();
            entry.writeContent(mem, freeMemory: true);
            final data = mem.getBytes();
            final copy = ArchiveFile.noCompress(entry.name, data.length, data);
            encoder.add(copy);
          }

          encoder.endEncode();
        } finally {
          inStream.closeSync();
          outStream.closeSync();
        }
      });

      final replacingSelf = p.normalize(outPath) == p.normalize(filePath);
      if (replacingSelf && !_closed) {
        await _inputStream.close();
      }

      final tmpFile = File(tmpPath);
      await tmpFile.rename(outPath);

      if (replacingSelf && !_closed) {
        final reopened = InputFileStream(filePath);
        final archive = ZipDecoder().decodeStream(reopened);
        _inputStream = reopened;
        _archive = archive;
        _entriesByName = {for (final f in _archive.files) f.name: f};
      }
    } catch (_) {
      final tmpFile = File(tmpPath);
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      // If we closed the source stream before rename failed, reopen it so the
      // live session remains usable.
      if (!_closed) {
        try {
          final reopened = InputFileStream(filePath);
          final archive = ZipDecoder().decodeStream(reopened);
          _inputStream = reopened;
          _archive = archive;
          _entriesByName = {for (final f in _archive.files) f.name: f};
        } catch (_) {}
      }
      rethrow;
    }
  }
}
