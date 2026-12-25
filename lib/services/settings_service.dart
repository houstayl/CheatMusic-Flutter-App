import 'dart:convert';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/color_schemes.dart';
import '../models/practice_section.dart';

/// Persisted user settings, library roots, recents, favorites, and color scheme state.
class AppSettings extends ChangeNotifier {
  static const _kRootDirs = 'root_directories';
  static const _kHasSelectedUserRoot = 'has_selected_user_root_directory';
  static const _kRecentFiles = 'recent_files';
  static const _kFavoriteFiles = 'favorite_files';
  static const _kSchemeId = 'active_scheme_id';
  static const _kCustomColors = 'custom_letter_colors';
  static const _kColorsEnabled = 'colors_enabled';
  static const _kAutoCenter = 'auto_center_by_barlines';
  static const _kStaveFocusMode = 'stave_focus_mode';
  static const _kHalfPageTurn = 'half_page_turn';
  static const _kContinuousScroll = 'continuous_scroll';
  static const _kHorizontalStaveStrip = 'horizontal_stave_strip';
  static const _kStaveVerticalPadding = 'stave_vertical_padding';
  static const _kShowPlayedNoteBoxes = 'show_played_note_boxes';
  static const _kShowPlayheadCursor = 'show_playhead_cursor';
  static const _kShowCursorDetectedNotes = 'show_cursor_detected_notes';
  static const _kLimitRecoveryToScreen = 'limit_recovery_to_screen';
  static const _kTwoPageSpread = 'two_page_spread_tablet';
  static const _kSavedPracticeSections = 'saved_practice_sections_v1';

  SharedPreferences? _prefs;

  List<String> _rootDirectories = [];
  bool _hasSelectedUserRootDirectory = false;
  List<String> _recentFiles = [];
  Set<String> _favoriteFiles = {};
  String _activeSchemeId = 'default';
  Map<String, Color> _customColors = Map<String, Color>.from(kDefaultCheatMusicColors);
  bool _colorsEnabled = true;
  bool _autoCenterByBarlines = true;
  bool _staveFocusMode = false;
  bool _halfPageTurn = false;
  bool _continuousScroll = true;
  bool _horizontalStaveStrip = false;
  double _staveVerticalPadding = 0.35;
  bool _showPlayedNoteBoxes = true;
  bool _showPlayheadCursor = true;
  bool _showCursorDetectedNotes = false;
  bool _limitRecoveryToScreen = true;
  bool _twoPageSpreadOnTablet = true;
  Map<String, List<PracticeSection>> _savedPracticeSections = {};

  List<String> get rootDirectories => List.unmodifiable(_rootDirectories);
  bool get hasSelectedUserRootDirectory => _hasSelectedUserRootDirectory;
  List<String> get recentFiles => List.unmodifiable(_recentFiles);
  Set<String> get favoriteFiles => Set.unmodifiable(_favoriteFiles);
  String get activeSchemeId => _activeSchemeId;
  Map<String, Color> get customColors => Map.unmodifiable(_customColors);
  bool get colorsEnabled => _colorsEnabled;
  bool get autoCenterByBarlines => _autoCenterByBarlines;
  bool get staveFocusMode => _staveFocusMode;
  bool get halfPageTurn => _halfPageTurn;
  bool get continuousScroll => _continuousScroll;
  bool get horizontalStaveStrip => _horizontalStaveStrip;
  double get staveVerticalPadding => _staveVerticalPadding;
  bool get showPlayedNoteBoxes => _showPlayedNoteBoxes;
  bool get showPlayheadCursor => _showPlayheadCursor;
  bool get showCursorDetectedNotes => _showCursorDetectedNotes;
  bool get limitRecoveryToScreen => _limitRecoveryToScreen;
  bool get twoPageSpreadOnTablet => _twoPageSpreadOnTablet;

  ColorSchemePreset get activeScheme {
    if (_activeSchemeId == 'custom') {
      return ColorSchemePreset(
        id: 'custom',
        name: 'Custom',
        description: 'Your personalized A–G color palette',
        colors: _customColors,
      );
    }
    return kBuiltInColorSchemes.firstWhere(
      (s) => s.id == _activeSchemeId,
      orElse: () => kBuiltInColorSchemes.first,
    );
  }

  List<ColorSchemePreset> get allSchemes => [
        ...kBuiltInColorSchemes,
        ColorSchemePreset(
          id: 'custom',
          name: 'Custom',
          description: 'Your personalized A–G color palette',
          colors: _customColors,
        ),
      ];

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    _rootDirectories = _prefs!.getStringList(_kRootDirs) ?? [];
    final savedUserRootFlag = _prefs!.getBool(_kHasSelectedUserRoot) ?? false;
    final hasCustomRoot = _rootDirectories.any(
      (d) =>
          !d.endsWith('/Starter Scores') &&
          !d.endsWith('\\Starter Scores') &&
          d != 'Starter Scores',
    );
    _hasSelectedUserRootDirectory = savedUserRootFlag || hasCustomRoot;
    _recentFiles = _prefs!.getStringList(_kRecentFiles) ?? [];
    _favoriteFiles = (_prefs!.getStringList(_kFavoriteFiles) ?? []).toSet();
    final savedScheme = _prefs!.getString(_kSchemeId) ?? 'default';
    _activeSchemeId = savedScheme == 'custom' ? 'custom' : 'default';
    _colorsEnabled = _prefs!.getBool(_kColorsEnabled) ?? true;
    _autoCenterByBarlines = _prefs!.getBool(_kAutoCenter) ?? true;
    _staveFocusMode = _prefs!.getBool(_kStaveFocusMode) ?? false;
    _halfPageTurn = _staveFocusMode && (_prefs!.getBool(_kHalfPageTurn) ?? false);
    _continuousScroll = _prefs!.getBool(_kContinuousScroll) ?? true;
    _horizontalStaveStrip = _prefs!.getBool(_kHorizontalStaveStrip) ?? false;
    _staveVerticalPadding = (_prefs!.getDouble(_kStaveVerticalPadding) ?? 0.35).clamp(0.0, 1.0);
    _showPlayedNoteBoxes = _prefs!.getBool(_kShowPlayedNoteBoxes) ?? true;
    _showPlayheadCursor = _prefs!.getBool(_kShowPlayheadCursor) ?? true;
    _showCursorDetectedNotes = _prefs!.getBool(_kShowCursorDetectedNotes) ?? false;
    _limitRecoveryToScreen = _prefs!.getBool(_kLimitRecoveryToScreen) ?? true;
    _twoPageSpreadOnTablet = _prefs!.getBool(_kTwoPageSpread) ?? true;

    final rawCustom = _prefs!.getString(_kCustomColors);
    if (rawCustom != null && rawCustom.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCustom) as Map<String, dynamic>;
        final restored = Map<String, Color>.from(kDefaultCheatMusicColors);
        for (final letter in kNoteLetters) {
          final argb = decoded[letter];
          if (argb is int) restored[letter] = Color(argb);
        }
        _customColors = restored;
      } catch (_) {}
    }

    final rawSections = _prefs!.getString(_kSavedPracticeSections);
    if (rawSections != null && rawSections.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawSections) as Map<String, dynamic>;
        final restored = <String, List<PracticeSection>>{};
        for (final entry in decoded.entries) {
          if (entry.value is List) {
            final list = <PracticeSection>[];
            for (final item in entry.value as List) {
              if (item is Map<String, dynamic>) {
                list.add(PracticeSection.fromJson(item));
              }
            }
            if (list.isNotEmpty) {
              restored[entry.key] = list;
            }
          }
        }
        _savedPracticeSections = restored;
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> addRootDirectory(String path, {bool userSelected = true}) async {
    final normalized = path.trim();
    if (normalized.isEmpty) return;
    bool changed = false;
    if (!_rootDirectories.contains(normalized)) {
      _rootDirectories = [..._rootDirectories, normalized];
      await _prefs?.setStringList(_kRootDirs, _rootDirectories);
      changed = true;
    }
    if (userSelected && !_hasSelectedUserRootDirectory) {
      _hasSelectedUserRootDirectory = true;
      await _prefs?.setBool(_kHasSelectedUserRoot, true);
      changed = true;
    }
    if (changed) {
      notifyListeners();
    }
  }

  Future<void> removeRootDirectory(String path) async {
    _rootDirectories = _rootDirectories.where((d) => d != path).toList();
    await _prefs?.setStringList(_kRootDirs, _rootDirectories);
    notifyListeners();
  }

  Future<void> recordRecentFile(String path) async {
    _recentFiles = [path, ..._recentFiles.where((f) => f != path)].take(30).toList();
    await _prefs?.setStringList(_kRecentFiles, _recentFiles);
    notifyListeners();
  }

  bool isFavorite(String path) => _favoriteFiles.contains(path);

  Future<void> toggleFavorite(String path) async {
    final next = Set<String>.from(_favoriteFiles);
    if (!next.add(path)) {
      next.remove(path);
    }
    _favoriteFiles = next;
    await _prefs?.setStringList(_kFavoriteFiles, _favoriteFiles.toList());
    notifyListeners();
  }

  Future<void> setColorsEnabled(bool enabled) async {
    if (_colorsEnabled == enabled) return;
    _colorsEnabled = enabled;
    await _prefs?.setBool(_kColorsEnabled, enabled);
    notifyListeners();
  }

  Future<void> setAutoCenterByBarlines(bool enabled) async {
    if (_autoCenterByBarlines == enabled) return;
    _autoCenterByBarlines = enabled;
    await _prefs?.setBool(_kAutoCenter, enabled);
    notifyListeners();
  }

  Future<void> setStaveFocusMode(bool enabled) async {
    if (_staveFocusMode == enabled && (enabled || !_halfPageTurn)) return;
    _staveFocusMode = enabled;
    if (enabled) {
      if (!_continuousScroll) {
        _continuousScroll = true;
        await _prefs?.setBool(_kContinuousScroll, true);
      }
      if (_horizontalStaveStrip) {
        _horizontalStaveStrip = false;
        await _prefs?.setBool(_kHorizontalStaveStrip, false);
      }
    } else if (_halfPageTurn) {
      _halfPageTurn = false;
      await _prefs?.setBool(_kHalfPageTurn, false);
    }
    await _prefs?.setBool(_kStaveFocusMode, enabled);
    notifyListeners();
  }

  Future<void> setHalfPageTurn(bool enabled) async {
    if (_halfPageTurn == enabled && (!enabled || _staveFocusMode)) return;
    _halfPageTurn = enabled;
    if (enabled) {
      if (!_staveFocusMode) {
        _staveFocusMode = true;
        await _prefs?.setBool(_kStaveFocusMode, true);
      }
      if (!_continuousScroll) {
        _continuousScroll = true;
        await _prefs?.setBool(_kContinuousScroll, true);
      }
      if (_horizontalStaveStrip) {
        _horizontalStaveStrip = false;
        await _prefs?.setBool(_kHorizontalStaveStrip, false);
      }
    }
    await _prefs?.setBool(_kHalfPageTurn, enabled);
    notifyListeners();
  }

  Future<void> setContinuousScroll(bool enabled) async {
    if (_continuousScroll == enabled) return;
    _continuousScroll = enabled;
    await _prefs?.setBool(_kContinuousScroll, enabled);
    notifyListeners();
  }

  Future<void> setHorizontalStaveStrip(bool enabled) async {
    if (_horizontalStaveStrip == enabled) return;
    _horizontalStaveStrip = enabled;
    if (enabled && _staveFocusMode) {
      _staveFocusMode = false;
      await _prefs?.setBool(_kStaveFocusMode, false);
    }
    if (enabled && _halfPageTurn) {
      _halfPageTurn = false;
      await _prefs?.setBool(_kHalfPageTurn, false);
    }
    await _prefs?.setBool(_kHorizontalStaveStrip, enabled);
    notifyListeners();
  }

  Future<void> setStaveVerticalPadding(double fraction) async {
    final clamped = fraction.clamp(0.0, 1.0);
    if ((_staveVerticalPadding - clamped).abs() < 0.001) return;
    _staveVerticalPadding = clamped;
    await _prefs?.setDouble(_kStaveVerticalPadding, clamped);
    notifyListeners();
  }

  Future<void> setShowPlayedNoteBoxes(bool enabled) async {
    if (_showPlayedNoteBoxes == enabled) return;
    _showPlayedNoteBoxes = enabled;
    await _prefs?.setBool(_kShowPlayedNoteBoxes, enabled);
    notifyListeners();
  }

  Future<void> setShowPlayheadCursor(bool enabled) async {
    if (_showPlayheadCursor == enabled) return;
    _showPlayheadCursor = enabled;
    await _prefs?.setBool(_kShowPlayheadCursor, enabled);
    notifyListeners();
  }

  Future<void> setShowCursorDetectedNotes(bool enabled) async {
    if (_showCursorDetectedNotes == enabled) return;
    _showCursorDetectedNotes = enabled;
    await _prefs?.setBool(_kShowCursorDetectedNotes, enabled);
    notifyListeners();
  }

  Future<void> setLimitRecoveryToScreen(bool enabled) async {
    if (_limitRecoveryToScreen == enabled) return;
    _limitRecoveryToScreen = enabled;
    await _prefs?.setBool(_kLimitRecoveryToScreen, enabled);
    notifyListeners();
  }

  Future<void> setTwoPageSpreadOnTablet(bool enabled) async {
    if (_twoPageSpreadOnTablet == enabled) return;
    _twoPageSpreadOnTablet = enabled;
    await _prefs?.setBool(_kTwoPageSpread, enabled);
    notifyListeners();
  }

  Future<void> setActiveScheme(String id) async {
    _activeSchemeId = id;
    await _prefs?.setString(_kSchemeId, id);
    notifyListeners();
  }

  Future<void> setCustomLetterColor(String letter, Color color) async {
    final key = letter.toLowerCase();
    _customColors = {..._customColors, key: color};
    _activeSchemeId = 'custom';
    final serialized = jsonEncode(
      _customColors.map((k, v) => MapEntry(k, v.toARGB32())),
    );
    await _prefs?.setString(_kCustomColors, serialized);
    await _prefs?.setString(_kSchemeId, 'custom');
    notifyListeners();
  }

  List<PracticeSection> savedPracticeSectionsFor(String filePath) {
    return List.unmodifiable(_savedPracticeSections[filePath] ?? const []);
  }

  Future<void> _persistPracticeSections() async {
    final encoded = jsonEncode(
      _savedPracticeSections.map(
        (path, list) => MapEntry(path, list.map((s) => s.toJson()).toList()),
      ),
    );
    await _prefs?.setString(_kSavedPracticeSections, encoded);
  }

  Future<void> savePracticeSection(String filePath, PracticeSection section) async {
    final existing = List<PracticeSection>.from(_savedPracticeSections[filePath] ?? const []);
    final idx = existing.indexWhere((s) => s.id == section.id);
    if (idx >= 0) {
      existing[idx] = section;
    } else {
      existing.add(section);
    }
    _savedPracticeSections = {..._savedPracticeSections, filePath: existing};
    await _persistPracticeSections();
    notifyListeners();
  }

  Future<void> deletePracticeSection(String filePath, String sectionId) async {
    final existing = List<PracticeSection>.from(_savedPracticeSections[filePath] ?? const []);
    existing.removeWhere((s) => s.id == sectionId);
    final next = Map<String, List<PracticeSection>>.from(_savedPracticeSections);
    if (existing.isEmpty) {
      next.remove(filePath);
    } else {
      next[filePath] = existing;
    }
    _savedPracticeSections = next;
    await _persistPracticeSections();
    notifyListeners();
  }

  Future<void> renamePracticeSection(String filePath, String sectionId, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final existing = List<PracticeSection>.from(_savedPracticeSections[filePath] ?? const []);
    final idx = existing.indexWhere((s) => s.id == sectionId);
    if (idx < 0) return;
    existing[idx] = existing[idx].copyWith(name: trimmed);
    _savedPracticeSections = {..._savedPracticeSections, filePath: existing};
    await _persistPracticeSections();
    notifyListeners();
  }
}
