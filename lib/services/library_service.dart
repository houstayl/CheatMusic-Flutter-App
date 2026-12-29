import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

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
  static const int _maxZipExtractedFiles = 2000;
  static const int _maxZipTotalBytes = 2 * 1024 * 1024 * 1024; // 2 GiB cap against zip bombs

  static bool _isAsciiDigit(int code) => code >= 48 && code <= 57;

  static int _toAsciiLower(int code) =>
      (code >= 65 && code <= 90) ? (code + 32) : code;

  /// Zero-allocation natural case-insensitive string comparison so numbers sort
  /// numerically: `1, 2, 3, 10, 100, 101` instead of `1, 10, 100, 101, 2, 3`.
  static int compareNatural(String a, String b) {
    final lenA = a.length;
    final lenB = b.length;
    int ia = 0;
    int ib = 0;
    int? zeroPadTieBreak;

    while (ia < lenA && ib < lenB) {
      final ca = a.codeUnitAt(ia);
      final cb = b.codeUnitAt(ib);
      final aIsDigit = _isAsciiDigit(ca);
      final bIsDigit = _isAsciiDigit(cb);

      if (aIsDigit && bIsDigit) {
        final startA = ia;
        final startB = ib;
        while (ia < lenA && _isAsciiDigit(a.codeUnitAt(ia))) {
          ia++;
        }
        while (ib < lenB && _isAsciiDigit(b.codeUnitAt(ib))) {
          ib++;
        }
        int nzA = startA;
        while (nzA < ia && a.codeUnitAt(nzA) == 48) {
          nzA++;
        }
        int nzB = startB;
        while (nzB < ib && b.codeUnitAt(nzB) == 48) {
          nzB++;
        }
        final sigLenA = ia - nzA;
        final sigLenB = ib - nzB;
        if (sigLenA != sigLenB) return sigLenA.compareTo(sigLenB);
        for (var k = 0; k < sigLenA; k++) {
          final diff = a.codeUnitAt(nzA + k) - b.codeUnitAt(nzB + k);
          if (diff != 0) return diff;
        }
        final totalLenA = ia - startA;
        final totalLenB = ib - startB;
        if (zeroPadTieBreak == null && totalLenA != totalLenB) {
          zeroPadTieBreak = totalLenA.compareTo(totalLenB);
        }
      } else {
        final la = _toAsciiLower(ca);
        final lb = _toAsciiLower(cb);
        if (la != lb) return la.compareTo(lb);
        ia++;
        ib++;
      }
    }

    if (ia < lenA) return 1;
    if (ib < lenB) return -1;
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

  static String _sanitizeTargetFolderName(String? folderName, String zipPath) {
    final raw = (folderName ?? p.basenameWithoutExtension(zipPath))
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]+'), '_')
        .trim();
    // Reject empty, ".", "..", or dot-only names that could escape destinationRoot.
    final strippedDots = raw.replaceAll('.', '').trim();
    if (raw.isEmpty || strippedDots.isEmpty || raw == '.' || raw == '..') {
      return 'Imported Pack';
    }
    return raw;
  }

  /// Safely extract all `.cmusic` and `.pdf` files from [zipPath] into
  /// `<destinationRoot>/<bundleFolder>/` on a background isolate using streaming
  /// I/O, defending against Zip Slip traversal, symlinks, zip bombs, and macOS
  /// metadata (`__MACOSX`) / hidden dotfiles.
  static Future<ZipImportResult> extractZipBundle({
    required String zipPath,
    required String destinationRoot,
    String? folderName,
  }) async {
    final zipFile = File(zipPath);
    if (!await zipFile.exists()) {
      throw FileSystemException('ZIP file not found', zipPath);
    }

    final safeFolder = _sanitizeTargetFolderName(folderName, zipPath);
    final rootDir = Directory(destinationRoot);
    if (!await rootDir.exists()) {
      await rootDir.create(recursive: true);
    }
    final canonicalRoot = p.normalize(rootDir.absolute.path);
    final targetDir = Directory(p.join(canonicalRoot, safeFolder));
    final canonicalTarget = p.normalize(targetDir.absolute.path);
    if (!p.isWithin(canonicalRoot, canonicalTarget)) {
      throw FileSystemException('Invalid target folder outside library root', safeFolder);
    }
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final result = await Isolate.run(() {
      final input = InputFileStream(zipPath);
      final extracted = <String>[];
      int cmusicCount = 0;
      int pdfCount = 0;
      int totalExtractedBytes = 0;

      try {
        final archive = ZipDecoder().decodeStream(input);
        for (final entry in archive.files) {
          if (!entry.isFile || entry.isSymbolicLink) continue;
          final normalizedName = entry.name.replaceAll('\\', '/');
          final parts = normalizedName.split('/').where((s) => s.isNotEmpty).toList();
          if (parts.isEmpty) continue;
          if (parts.any((seg) =>
              seg == '__MACOSX' || seg == '..' || seg == '.' || seg.startsWith('.'))) {
            continue;
          }

          final ext = p.extension(parts.last).toLowerCase();
          if (ext != '.cmusic' && ext != '.pdf') continue;

          if (extracted.length >= _maxZipExtractedFiles) {
            throw const FormatException(
              'ZIP bundle exceeds maximum allowed file count ($_maxZipExtractedFiles).',
            );
          }
          if (entry.size > 0 && totalExtractedBytes + entry.size > _maxZipTotalBytes) {
            throw const FormatException(
              'ZIP bundle exceeds maximum allowed uncompressed size.',
            );
          }

          // Avoid double-nesting when the ZIP already wraps all files in a folder matching safeFolder.
          final relParts =
              (parts.length > 1 && parts.first.toLowerCase() == safeFolder.toLowerCase())
                  ? parts.sublist(1)
                  : parts;
          final outPath = p.normalize(p.joinAll([canonicalTarget, ...relParts]));
          if (!p.isWithin(canonicalTarget, outPath)) {
            continue;
          }

          final outFile = File(outPath);
          outFile.parent.createSync(recursive: true);
          final outStream = OutputFileStream(outPath);
          try {
            entry.writeContent(outStream, freeMemory: true);
          } finally {
            outStream.closeSync();
          }

          final writtenSize = outFile.lengthSync();
          totalExtractedBytes += writtenSize;
          if (totalExtractedBytes > _maxZipTotalBytes) {
            try {
              outFile.deleteSync();
            } catch (_) {}
            throw const FormatException(
              'ZIP bundle exceeds maximum allowed uncompressed size.',
            );
          }

          extracted.add(outFile.path);
          if (ext == '.cmusic') {
            cmusicCount++;
          } else {
            pdfCount++;
          }
        }
      } finally {
        input.closeSync();
      }

      return (
        extracted: extracted,
        cmusicCount: cmusicCount,
        pdfCount: pdfCount,
      );
    });

    return ZipImportResult(
      targetDirectory: targetDir.path,
      extractedFiles: result.extracted,
      cmusicCount: result.cmusicCount,
      pdfCount: result.pdfCount,
    );
  }

  /// Convert a `file://` URI or Android primary external-storage tree URI into a filesystem path.
  /// Returns `null` for unsupported SAF providers rather than a broken `content://` string.
  static String? _uriToReadablePath(Uri uri) {
    if (uri.scheme == 'file') {
      return uri.toFilePath();
    }
    // Android SAF tree URI for primary/removable storage:
    // content://com.android.externalstorage.documents/tree/primary%3AMusic%2FSheets
    if (uri.scheme == 'content' && uri.host == 'com.android.externalstorage.documents') {
      final segments = uri.pathSegments;
      final treeIdx = segments.indexOf('tree');
      if (treeIdx != -1 && treeIdx + 1 < segments.length) {
        final spec = Uri.decodeComponent(segments[treeIdx + 1]);
        if (spec.startsWith('primary:')) {
          final rel = spec.substring('primary:'.length);
          return rel.isEmpty ? '/storage/emulated/0' : '/storage/emulated/0/$rel';
        }
        if (spec.startsWith('home:')) {
          final rel = spec.substring('home:'.length);
          return rel.isEmpty
              ? '/storage/emulated/0/Documents'
              : '/storage/emulated/0/Documents/$rel';
        }
        final colonIdx = spec.indexOf(':');
        if (colonIdx != -1) {
          final volume = spec.substring(0, colonIdx);
          final rel = spec.substring(colonIdx + 1);
          return rel.isEmpty ? '/storage/$volume' : '/storage/$volume/$rel';
        }
      }
      return null;
    }
    if (uri.scheme == 'content') {
      return null;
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

        if (entity is Directory) {
          final stat = await entity.stat();
          items.add(LibraryItem(
            path: entity.path,
            name: name,
            type: LibraryItemType.folder,
            modified: stat.modified,
            sizeBytes: 0,
          ));
        } else if (entity is File) {
          final ext = p.extension(name).toLowerCase();
          if (ext != '.cmusic' && ext != '.pdf') continue;
          final stat = await entity.stat();
          items.add(LibraryItem(
            path: entity.path,
            name: name,
            type: ext == '.cmusic' ? LibraryItemType.cmusic : LibraryItemType.pdf,
            modified: stat.modified,
            sizeBytes: stat.size,
          ));
        }
      }
    } catch (_) {
      // Skip unreadable directories cleanly.
    }

    items.sort((a, b) => compareItems(a, b, foldersFirst: true));
    return items;
  }

  /// Recursively find all `.cmusic` and `.pdf` files under [rootDirs], optionally filtered by [query].
  /// Uses iterative BFS with per-directory error isolation so a single unreadable subfolder
  /// (e.g. `Android/data`) never aborts the rest of the scan.
  static Future<List<LibraryItem>> scanAllFiles(
    List<String> rootDirs, {
    String query = '',
  }) async {
    final q = query.trim().toLowerCase();
    final results = <LibraryItem>[];
    final seenFiles = <String>{};
    final visitedDirs = <String>{};
    final queue = Queue<Directory>();

    for (final root in rootDirs) {
      final normalized = p.normalize(root);
      if (visitedDirs.add(normalized)) {
        final dir = Directory(normalized);
        if (await dir.exists()) {
          queue.add(dir);
        }
      }
    }

    while (queue.isNotEmpty) {
      final current = queue.removeFirst();
      try {
        await for (final entity in current.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;

          if (entity is Directory) {
            final normalizedDir = p.normalize(entity.path);
            if (visitedDirs.add(normalizedDir)) {
              queue.add(entity);
            }
          } else if (entity is File) {
            final normalizedFile = p.normalize(entity.path);
            if (!seenFiles.add(normalizedFile)) continue;
            final ext = p.extension(name).toLowerCase();
            if (ext != '.cmusic' && ext != '.pdf') continue;
            if (q.isNotEmpty && !name.toLowerCase().contains(q)) continue;
            try {
              final stat = await entity.stat();
              results.add(LibraryItem(
                path: entity.path,
                name: name,
                type: ext == '.cmusic' ? LibraryItemType.cmusic : LibraryItemType.pdf,
                modified: stat.modified,
                sizeBytes: stat.size,
              ));
            } catch (_) {}
          }
        }
      } catch (_) {
        // Skip unreadable subdirectory without aborting sibling folders.
      }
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
}
