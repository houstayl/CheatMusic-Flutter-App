import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'cmusic_archive_service.dart';

enum LibraryItemType { folder, cmusic, pdf }

/// Summary returned after importing a composer `.zip` bundle into the library.
class ZipImportResult {
  final String targetDirectory;
  final List<String> extractedFiles;
  final int cmusicCount;
  final int pdfCount;

  const ZipImportResult({
    required this.targetDirectory,
    required this.extractedFiles,
    required this.cmusicCount,
    required this.pdfCount,
  });

  int get totalCount => cmusicCount + pdfCount;
}

/// Represents a folder, `.cmusic` score, or `.pdf` file in the library.
class LibraryItem {
  final String path;
  final String name;
  final LibraryItemType type;
  final DateTime modified;
  final int sizeBytes;

  const LibraryItem({
    required this.path,
    required this.name,
    required this.type,
    required this.modified,
    required this.sizeBytes,
  });

  String get displayName =>
      type == LibraryItemType.folder ? name : p.basenameWithoutExtension(name);
}

/// Manages local folder selection, ZIP bundle import, hierarchical browsing, search, and natural sorting.
class LibraryService {
  static final Map<String, Uint8List?> _memoryThumbCache = {};
  static final RegExp _naturalTokenRegex = RegExp(r'\d+|\D+');
  static final RegExp _leadingZerosRegex = RegExp(r'^0+');

  /// Natural case-insensitive string comparison so numbers sort numerically:
  /// `1, 2, 3, 10, 100, 101` instead of `1, 10, 100, 101, 2, 3`.
  static int compareNatural(String a, String b) {
    final matchesA = _naturalTokenRegex.allMatches(a).toList();
    final matchesB = _naturalTokenRegex.allMatches(b).toList();
    final minLen = matchesA.length < matchesB.length ? matchesA.length : matchesB.length;
    int? zeroPadTieBreak;

    for (var i = 0; i < minLen; i++) {
      final ca = matchesA[i].group(0)!;
      final cb = matchesB[i].group(0)!;
      final aIsDigit = ca.codeUnitAt(0) >= 48 && ca.codeUnitAt(0) <= 57;
      final bIsDigit = cb.codeUnitAt(0) >= 48 && cb.codeUnitAt(0) <= 57;

      if (aIsDigit && bIsDigit) {
        final na = ca.replaceFirst(_leadingZerosRegex, '');
        final nb = cb.replaceFirst(_leadingZerosRegex, '');
        final lenCmp = na.length.compareTo(nb.length);
        if (lenCmp != 0) return lenCmp;
        final valCmp = na.compareTo(nb);
        if (valCmp != 0) return valCmp;
        if (zeroPadTieBreak == null && ca.length != cb.length) {
          zeroPadTieBreak = ca.length.compareTo(cb.length);
        }
      } else {
        final strCmp = ca.toLowerCase().compareTo(cb.toLowerCase());
        if (strCmp != 0) return strCmp;
      }
    }

    final countCmp = matchesA.length.compareTo(matchesB.length);
    if (countCmp != 0) return countCmp;
    if (zeroPadTieBreak != null && zeroPadTieBreak != 0) return zeroPadTieBreak;
    final lowerCmp = a.toLowerCase().compareTo(b.toLowerCase());
    return lowerCmp != 0 ? lowerCmp : a.compareTo(b);
  }

  /// Compare two [LibraryItem]s naturally (optionally keeping folders before files).
  static int compareItems(LibraryItem a, LibraryItem b, {bool foldersFirst = true}) {
    if (foldersFirst) {
      if (a.type == LibraryItemType.folder && b.type != LibraryItemType.folder) {
        return -1;
      }
      if (a.type != LibraryItemType.folder && b.type == LibraryItemType.folder) {
        return 1;
      }
    }
    final displayCmp = compareNatural(a.displayName, b.displayName);
    if (displayCmp != 0) return displayCmp;
    return compareNatural(a.name, b.name);
  }

  /// Ensure storage permissions are granted on Android before scanning folders.
  static Future<bool> ensureStoragePermission() async {
    if (!Platform.isAndroid) return true;
    if (await Permission.manageExternalStorage.isGranted) return true;
    final manageStatus = await Permission.manageExternalStorage.request();
    if (manageStatus.isGranted) return true;
    final storageStatus = await Permission.storage.request();
    return storageStatus.isGranted;
  }

  /// Prompt the user to pick a root directory containing `.cmusic` / `.pdf` files.
  static Future<String?> pickRootDirectory() async {
    await ensureStoragePermission();
    final uri = await FilePicker.pickDirectory(
      dialogTitle: 'Select Sheet Music Root Folder',
    );
    if (uri == null) return null;
    return _uriToReadablePath(uri);
  }

  /// Prompt the user to open a single `.cmusic` or `.pdf` file directly.
  static Future<String?> pickSingleFile() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Open .cmusic or .pdf File',
      type: FileType.custom,
      allowedExtensions: const ['cmusic', 'pdf'],
    );
    return picked?.path;
  }

  /// Prompt the user to select a `.zip` composer bundle to extract into the library.
  static Future<String?> pickZipFile() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Import .zip Sheet Music Pack',
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
    return picked?.path;
  }

  /// Safely extract all `.cmusic` and `.pdf` files from [zipPath] into
  /// `<destinationRoot>/<bundleFolder>/`, defending against Zip Slip traversal and skipping
  /// macOS metadata (`__MACOSX`) and hidden dotfiles.
  static Future<ZipImportResult> extractZipBundle({
    required String zipPath,
    required String destinationRoot,
    String? folderName,
  }) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw FileSystemException('ZIP file not found', zipPath);
    }

    final rawBytes = await zipFile.readAsBytes();
    final archive = ZipDecoder().decodeBytes(rawBytes);

    final rawFolder = (folderName ?? p.basenameWithoutExtension(zipPath))
        .replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_')
        .trim();
    final safeFolder = rawFolder.isEmpty ? 'Imported Pack' : rawFolder;
    final targetDir = Directory(p.join(destinationRoot, safeFolder));
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    final canonicalTarget = p.normalize(targetDir.absolute.path);

    final extracted = <String>[];
    int cmusicCount = 0;
    int pdfCount = 0;

    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final normalizedName = entry.name.replaceAll('\\', '/');
      final parts = normalizedName.split('/').where((s) => s.isNotEmpty).toList();
      if (parts.isEmpty) continue;
      if (parts.any((seg) => seg == '__MACOSX' || seg == '..' || seg == '.' || seg.startsWith('.'))) {
        continue;
      }

      final ext = p.extension(parts.last).toLowerCase();
      if (ext != '.cmusic' && ext != '.pdf') continue;

      // Avoid double-nesting when the ZIP already wraps all files in a folder matching safeFolder.
      final relParts = (parts.length > 1 && parts.first.toLowerCase() == safeFolder.toLowerCase())
          ? parts.sublist(1)
          : parts;
      final outPath = p.normalize(p.joinAll([canonicalTarget, ...relParts]));
      if (!p.isWithin(canonicalTarget, outPath)) {
        continue;
      }

      final outFile = File(outPath);
      await outFile.parent.create(recursive: true);
      await outFile.writeAsBytes(entry.content, flush: true);
      extracted.add(outFile.path);
      if (ext == '.cmusic') {
        cmusicCount++;
      } else {
        pdfCount++;
      }
    }

    return ZipImportResult(
      targetDirectory: targetDir.path,
      extractedFiles: extracted,
      cmusicCount: cmusicCount,
      pdfCount: pdfCount,
    );
  }

  /// Convert a `file://` URI or Android primary external-storage tree URI into a filesystem path.
  static String? _uriToReadablePath(Uri uri) {
    if (uri.scheme == 'file') {
      return uri.toFilePath();
    }
    // Android SAF tree URI for primary storage:
    // content://com.android.externalstorage.documents/tree/primary%3AMusic%2FSheets
    if (uri.scheme == 'content' && uri.host == 'com.android.externalstorage.documents') {
      final decoded = Uri.decodeComponent(uri.path);
      final treeIdx = decoded.indexOf('/tree/');
      if (treeIdx != -1) {
        final spec = decoded.substring(treeIdx + '/tree/'.length);
        if (spec.startsWith('primary:')) {
          final rel = spec.substring('primary:'.length);
          return rel.isEmpty ? '/storage/emulated/0' : '/storage/emulated/0/$rel';
        }
        final colonIdx = spec.indexOf(':');
        if (colonIdx != -1) {
          final volume = spec.substring(0, colonIdx);
          final rel = spec.substring(colonIdx + 1);
          return rel.isEmpty ? '/storage/$volume' : '/storage/$volume/$rel';
        }
      }
    }
    return uri.toString();
  }

  /// List immediate subfolders and `.cmusic` / `.pdf` files in [dirPath].
  static Future<List<LibraryItem>> listDirectory(String dirPath) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return [];

    final items = <LibraryItem>[];
    try {
      await for (final entity in dir.list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (name.startsWith('.')) continue;

        final stat = await entity.stat();
        if (entity is Directory) {
          items.add(LibraryItem(
            path: entity.path,
            name: name,
            type: LibraryItemType.folder,
            modified: stat.modified,
            sizeBytes: 0,
          ));
        } else if (entity is File) {
          final ext = p.extension(name).toLowerCase();
          if (ext == '.cmusic') {
            items.add(LibraryItem(
              path: entity.path,
              name: name,
              type: LibraryItemType.cmusic,
              modified: stat.modified,
              sizeBytes: stat.size,
            ));
          } else if (ext == '.pdf') {
            items.add(LibraryItem(
              path: entity.path,
              name: name,
              type: LibraryItemType.pdf,
              modified: stat.modified,
              sizeBytes: stat.size,
            ));
          }
        }
      }
    } catch (_) {
      // Skip unreadable directories cleanly.
    }

    items.sort((a, b) => compareItems(a, b, foldersFirst: true));
    return items;
  }

  /// Recursively find all `.cmusic` and `.pdf` files under [rootDirs], optionally filtered by [query].
  static Future<List<LibraryItem>> scanAllFiles(
    List<String> rootDirs, {
    String query = '',
  }) async {
    final q = query.trim().toLowerCase();
    final results = <LibraryItem>[];
    final seen = <String>{};

    for (final root in rootDirs) {
      final dir = Directory(root);
      if (!await dir.exists()) continue;
      try {
        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          if (!seen.add(entity.path)) continue;
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          final ext = p.extension(name).toLowerCase();
          if (ext != '.cmusic' && ext != '.pdf') continue;
          if (q.isNotEmpty && !name.toLowerCase().contains(q)) continue;
          final stat = await entity.stat();
          results.add(LibraryItem(
            path: entity.path,
            name: name,
            type: ext == '.cmusic' ? LibraryItemType.cmusic : LibraryItemType.pdf,
            modified: stat.modified,
            sizeBytes: stat.size,
          ));
        }
      } catch (_) {}
    }

    results.sort((a, b) => compareItems(a, b, foldersFirst: false));
    return results;
  }

  /// Build a [LibraryItem] for an existing file path (used for Recents / Favorites).
  static Future<LibraryItem?> itemFromFilePath(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) return null;
    final name = p.basename(filePath);
    final ext = p.extension(name).toLowerCase();
    if (ext != '.cmusic' && ext != '.pdf') return null;
    final stat = await file.stat();
    return LibraryItem(
      path: filePath,
      name: name,
      type: ext == '.cmusic' ? LibraryItemType.cmusic : LibraryItemType.pdf,
      modified: stat.modified,
      sizeBytes: stat.size,
    );
  }

  /// Return cached thumbnail PNG bytes for a `.cmusic` file (page 0).
  static Future<Uint8List?> getCmusicThumbnail(String filePath, DateTime modified) async {
    final key = '${filePath}_${modified.millisecondsSinceEpoch}';
    if (_memoryThumbCache.containsKey(key)) {
      return _memoryThumbCache[key];
    }

    try {
      final tempDir = await getTemporaryDirectory();
      final thumbDir = Directory(p.join(tempDir.path, 'cmusic_thumbs'));
      if (!await thumbDir.exists()) {
        await thumbDir.create(recursive: true);
      }
      final hash = md5.convert(utf8.encode(key)).toString();
      final thumbFile = File(p.join(thumbDir.path, '$hash.png'));
      if (await thumbFile.exists()) {
        final cached = await thumbFile.readAsBytes();
        _memoryThumbCache[key] = cached;
        return cached;
      }

      final extracted = await CmusicArchiveSession.extractFirstPagePng(filePath);
      if (extracted != null) {
        await thumbFile.writeAsBytes(extracted);
      }
      _memoryThumbCache[key] = extracted;
      return extracted;
    } catch (_) {
      return null;
    }
  }
}
