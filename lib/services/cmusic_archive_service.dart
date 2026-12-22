import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../models/cmusic_models.dart';

/// Live open `.cmusic` ZIP session allowing fast lazy page-image extraction.
class CmusicArchiveSession {
  final String filePath;
  final CmusicDocument document;
  final Archive _archive;
  final Map<String, ArchiveFile> _entriesByName;

  CmusicArchiveSession._({
    required this.filePath,
    required this.document,
    required Archive archive,
  })  : _archive = archive,
        _entriesByName = {for (final f in archive.files) f.name: f};

  /// Load `annotations.json` and index ZIP entries without decoding page PNGs yet.
  static Future<CmusicArchiveSession> open(String filePath) async {
    final bytes = await File(filePath).readAsBytes();
    final archive = ZipDecoder().decodeBytes(bytes);
    final annEntry = archive.findFile('annotations.json');
    if (annEntry == null) {
      throw const FormatException('Invalid .cmusic file: missing annotations.json');
    }
    final jsonStr = utf8.decode(annEntry.content as List<int>);
    final jsonMap = jsonDecode(jsonStr) as Map<String, dynamic>;
    final doc = CmusicDocument.fromJson(jsonMap, filePath);
    if (doc.fileName.isEmpty) {
      doc.fileName = p.basenameWithoutExtension(filePath);
    }
    return CmusicArchiveSession._(
      filePath: filePath,
      document: doc,
      archive: archive,
    );
  }

  /// Return raw PNG bytes for page [pageIndex] (`images/page_<i>.png`).
  Uint8List? readPageImageBytes(int pageIndex) {
    if (pageIndex < 0 || pageIndex >= document.pages.length) return null;
    final entryName = document.pages[pageIndex].imageEntry ?? 'images/page_$pageIndex.png';
    final entry = _entriesByName[entryName];
    if (entry == null) return null;
    return entry.content;
  }

  /// Return raw B&W PNG bytes for page [pageIndex] (`bw/page_<i>.png`).
  Uint8List? readPageBwBytes(int pageIndex) {
    if (pageIndex < 0 || pageIndex >= document.pages.length) return null;
    final entryName = document.pages[pageIndex].bwImageEntry ?? 'bw/page_$pageIndex.png';
    final entry = _entriesByName[entryName];
    if (entry == null) return null;
    return entry.content;
  }

  /// Fast lossless save: rewrites only `annotations.json` (DEFLATED) and preserves
  /// all PNG entries verbatim (STORED) with an atomic temp-file swap.
  Future<void> save({String? targetPath}) async {
    final outPath = targetPath ?? filePath;
    final outArchive = Archive();

    final jsonBytes = utf8.encode(jsonEncode(document.toJson()));
    final annFile = ArchiveFile.bytes('annotations.json', jsonBytes);
    outArchive.addFile(annFile);

    for (final entry in _archive.files) {
      if (entry.name == 'annotations.json') continue;
      final data = entry.content;
      final copy = ArchiveFile.noCompress(entry.name, data.length, data);
      outArchive.addFile(copy);
    }

    final zipBytes = ZipEncoder().encode(outArchive);

    final tmpPath = '$outPath.tmp';
    final tmpFile = File(tmpPath);
    try {
      await tmpFile.writeAsBytes(zipBytes, flush: true);
      await tmpFile.rename(outPath);
    } catch (_) {
      if (await tmpFile.exists()) {
        try {
          await tmpFile.delete();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Quickly extract first page PNG bytes for library thumbnails.
  static Future<Uint8List?> extractFirstPagePng(String filePath) async {
    try {
      final bytes = await File(filePath).readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes);
      final page0 = archive.findFile('images/page_0.png');
      return page0?.content;
    } catch (_) {
      return null;
    }
  }
}
