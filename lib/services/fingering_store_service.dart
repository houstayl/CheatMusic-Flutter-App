import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/fingering_annotation.dart';

/// Persists per-score fingering annotations in app-private JSON files outside `.cmusic` archives.
///
/// `.cmusic` files are never modified by fingering annotations.
class FingeringStoreService {
  static const int _schemaVersion = 1;
  static final Map<String, Future<void>> _writeQueues = {};
  static int _tmpCounter = 0;

  final Directory? baseDirOverride;

  const FingeringStoreService({this.baseDirOverride});

  Future<Directory> _resolveRootDir() async {
    if (baseDirOverride != null) {
      final dir = Directory(p.join(baseDirOverride!.path, 'fingerings'));
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      return dir;
    }
    Directory parent;
    try {
      parent = await getApplicationSupportDirectory();
    } catch (_) {
      parent = Directory.systemTemp;
    }
    final dir = Directory(p.join(parent.path, 'fingerings'));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Deterministic sidecar JSON filename derived from the canonical score path.
  static String storageFileNameFor(String scorePath) {
    final normalized = p.normalize(scorePath);
    final digest = sha256.convert(utf8.encode(normalized)).toString();
    return '$digest.json';
  }

  Future<File> storageFileFor(String scorePath) async {
    final dir = await _resolveRootDir();
    return File(p.join(dir.path, storageFileNameFor(scorePath)));
  }

  /// Load all external fingering annotations saved for [scorePath].
  Future<List<FingeringAnnotation>> load(String scorePath) async {
    if (scorePath.trim().isEmpty) return const [];
    try {
      final file = await storageFileFor(scorePath);
      if (!file.existsSync()) return const [];
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return const [];
      final rawList = decoded['fingerings'];
      if (rawList is! List) return const [];
      final out = <FingeringAnnotation>[];
      for (final item in rawList) {
        if (item is Map<String, dynamic>) {
          try {
            out.add(FingeringAnnotation.fromJson(item));
          } catch (_) {
            // Skip malformed individual entries without discarding valid annotations.
          }
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Atomically save [annotations] for [scorePath] in external app storage (never mutates `.cmusic`).
  /// Serialized per target file path so rapid taps cannot race on `.tmp` writes.
  Future<void> save(String scorePath, List<FingeringAnnotation> annotations) async {
    if (scorePath.trim().isEmpty) return;
    final file = await storageFileFor(scorePath);
    final snapshot = List<FingeringAnnotation>.unmodifiable(annotations);
    final queueKey = file.path;

    final prev = _writeQueues[queueKey] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) async {
      if (snapshot.isEmpty) {
        if (await file.exists()) {
          try {
            await file.delete();
          } catch (_) {}
        }
        return;
      }
      final payload = jsonEncode({
        'version': _schemaVersion,
        'scorePath': p.normalize(scorePath),
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
        'fingerings': snapshot.map((e) => e.toJson()).toList(growable: false),
      });
      final uniqueSuffix = '${DateTime.now().microsecondsSinceEpoch}_${++_tmpCounter}';
      final tmpFile = File('${file.path}.$uniqueSuffix.tmp');
      try {
        await tmpFile.writeAsString(payload, flush: true);
        await tmpFile.rename(file.path);
      } catch (_) {
        if (await tmpFile.exists()) {
          try {
            await tmpFile.delete();
          } catch (_) {}
        }
        rethrow;
      }
    });
    _writeQueues[queueKey] = next;
    try {
      await next;
    } finally {
      if (identical(_writeQueues[queueKey], next)) {
        _writeQueues.remove(queueKey);
      }
    }
  }
}
