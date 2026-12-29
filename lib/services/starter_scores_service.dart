import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'settings_service.dart';

/// Bundled public-domain starter `.cmusic` scores installed on first launch so new users
/// can explore colored notes, Horizontal Scroll, and live score tracking immediately.
class StarterScoresService {
  static const String _kSeededKey = 'starter_scores_seeded_v2';

  static const List<String> starterAssetPaths = [
    'assets/starter_scores/Bach Minuet in G major, BWV Anh. 114.cmusic',
    'assets/starter_scores/Bach Well-Tempered Clavier Book 1 No. 1 in C major, BWV 846.cmusic',
    'assets/starter_scores/Beethoven Für Elise, WoO 59.cmusic',
    'assets/starter_scores/Beethoven Piano Sonata No. 14 Mov 1.cmusic',
    'assets/starter_scores/Brahms 6 Piano Pieces, Op. 118 No. 2 in A major (Intermezzo).cmusic',
    'assets/starter_scores/Chopin Nocturne No. 2 in E-flat major, Op. 9 No. 2.cmusic',
    'assets/starter_scores/Chopin Preludes, Op. 28 No. 4 in E minor.cmusic',
    'assets/starter_scores/Mozart Piano Sonata No. 16, K. 545 Mov 1.cmusic',
  ];

  /// Copy all bundled starter `.cmusic` files into [targetDir] if not already present.
  /// Returns the list of file paths present in [targetDir] after installation.
  static Future<List<String>> installIntoDirectory(
    Directory targetDir, {
    AssetBundle? bundle,
  }) async {
    final assetBundle = bundle ?? rootBundle;
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }

    final installed = <String>[];
    for (final assetPath in starterAssetPaths) {
      final fileName = p.basename(assetPath);
      final outFile = File(p.join(targetDir.path, fileName));
      final needsWrite = !await outFile.exists() || (await outFile.length()) == 0;
      if (needsWrite) {
        final data = await assetBundle.load(assetPath);
        final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
        final tmpFile = File(
          '${outFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
        );
        try {
          await tmpFile.writeAsBytes(bytes, flush: true);
          await tmpFile.rename(outFile.path);
        } catch (_) {
          if (await tmpFile.exists()) {
            try {
              await tmpFile.delete();
            } catch (_) {}
          }
          rethrow;
        }
      }
      installed.add(outFile.path);
    }
    return installed;
  }

  /// Seed starter `.cmusic` scores once on first launch and register the Starter Scores folder
  /// in [settings] when no library folder has been configured yet.
  static Future<String?> ensureInstalled(
    AppSettings settings, {
    bool force = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final alreadySeeded = prefs.getBool(_kSeededKey) ?? false;
      if (alreadySeeded && !force) return null;

      final docsDir = await getApplicationDocumentsDirectory();
      final starterDir = Directory(p.join(docsDir.path, 'Starter Scores'));
      final files = await installIntoDirectory(starterDir);
      if (files.isEmpty) return null;

      if (settings.rootDirectories.isEmpty || force) {
        await settings.addRootDirectory(starterDir.path, userSelected: false);
      }
      await prefs.setBool(_kSeededKey, true);
      return starterDir.path;
    } catch (_) {
      return null;
    }
  }
}
