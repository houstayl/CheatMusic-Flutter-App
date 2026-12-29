import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/color_schemes.dart';
import '../models/fingering_annotation.dart';
import '../models/hand_isolation.dart';
import '../models/practice_section.dart';
import '../models/score_last_position.dart';
import '../theme/app_colors.dart';

/// Available file-menu / library UI layouts that the user can swap between.
enum LibraryViewStyle {
  cards('cards', 'Cards', 'Spacious rounded score cards'),
  compact('compact', 'Compact List', 'High-density rows to fit more scores'),
  grid('grid', 'Grid Tiles', 'Multi-column visual folder & score tiles'),
  shelf('shelf', 'Split Shelf', 'Folders grouped on top, scores below');

  final String id;
  final String label;
  final String description;

  const LibraryViewStyle(this.id, this.label, this.description);

  static LibraryViewStyle fromId(String? raw) {
    for (final style in values) {
      if (style.id == raw) return style;
    }
    return LibraryViewStyle.cards;
  }
}

/// Persisted user settings, library roots, recents, favorites, and color scheme state.
class AppSettings extends ChangeNotifier {
  static const _kRootDirs = 'root_directories';
  static const _kHasSelectedUserRoot = 'has_selected_user_root_directory';
  static const _kLastActiveRootDir = 'last_active_root_directory';
  static const _kLastBrowseDir = 'last_browse_directory';
  static const _kLibraryViewStyle = 'library_view_style';
  static const _kLibraryColorTheme = 'library_color_theme_v1';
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
  static const _kScoreLastPositions = 'score_last_positions_v1';
  static const _kHandIsolationMode = 'hand_isolation_mode_v1';
  static const _kShowMiniPiano = 'show_mini_piano_v1';
  static const _kShowPianoNoteStrips = 'show_piano_note_strips_v1';
  static const _kScorePlaybackBpm = 'score_playback_bpm_v1';
  static const _kShowFingerings = 'show_fingerings_v1';
  static const _kFingeringSize = 'fingering_size_v1';
  static const _kFingeringNoteSnap = 'fingering_note_snap_v1';
  static const _kMetronomeBpm = 'metronome_bpm_v1';
  static const _kMetronomeBeats = 'metronome_beats_v1';
  static const _kMetronomeAccentFirst = 'metronome_accent_first_v1';
  static const _kMetronomeVolume = 'metronome_volume_v1';
  static const _kMetronomeSoundEnabled = 'metronome_sound_enabled_v1';

  SharedPreferences? _prefs;
  final ValueNotifier<LibraryColorTheme> _themeNotifier =
      ValueNotifier<LibraryColorTheme>(LibraryColorTheme.midnightTeal);
  final ValueNotifier<int> _libraryRevision = ValueNotifier<int>(0);
  int _modeWriteEpoch = 0;

  /// Scoped notifier that only fires when the app's [LibraryColorTheme] changes.
  ValueListenable<LibraryColorTheme> get themeNotifier => _themeNotifier;

  /// Scoped counter that only increments when library roots, recents, favorites,
  /// view style, or color theme change — preventing background disk rescans on
  /// unrelated reader slider/toggle tweaks.
  ValueListenable<int> get libraryRevision => _libraryRevision;

  String _normPath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return '';
    return p.normalize(trimmed);
  }

  void _bumpLibraryRevision() {
    _libraryRevision.value++;
  }

  @override
  void dispose() {
    _themeNotifier.dispose();
    _libraryRevision.dispose();
    super.dispose();
  }

  List<String> _rootDirectories = [];
  bool _hasSelectedUserRootDirectory = false;
  String? _lastActiveRootDirectory;
  String? _lastBrowseDirectory;
  LibraryViewStyle _libraryViewStyle = LibraryViewStyle.cards;
  LibraryColorTheme _libraryColorTheme = LibraryColorTheme.midnightTeal;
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
  Map<String, ScoreLastPosition> _scoreLastPositions = {};
  HandIsolationMode _handIsolationMode = HandIsolationMode.both;
  bool _showMiniPiano = false;
  bool _showPianoNoteStrips = false;
  int _scorePlaybackBpm = 100;
  bool _showFingerings = true;
  FingeringSize _fingeringSize = FingeringSize.medium;
  bool _fingeringNoteSnap = true;
  int _metronomeBpm = 100;
  int _metronomeBeatsPerMeasure = 4;
  bool _metronomeAccentFirst = true;
  double _metronomeVolume = 0.85;
  bool _metronomeSoundEnabled = true;

  List<String> get rootDirectories => List.unmodifiable(_rootDirectories);
  bool get hasSelectedUserRootDirectory => _hasSelectedUserRootDirectory;
  String? get lastActiveRootDirectory => _lastActiveRootDirectory;
  String? get lastBrowseDirectory => _lastBrowseDirectory;
  LibraryViewStyle get libraryViewStyle => _libraryViewStyle;
  LibraryColorTheme get libraryColorTheme => _libraryColorTheme;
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
  HandIsolationMode get handIsolationMode => _handIsolationMode;
  bool get showMiniPiano => _showMiniPiano;
  bool get showPianoNoteStrips => _showPianoNoteStrips;
  int get scorePlaybackBpm => _scorePlaybackBpm;
  bool get showFingerings => _showFingerings;
  FingeringSize get fingeringSize => _fingeringSize;
  bool get fingeringNoteSnap => _fingeringNoteSnap;
  int get metronomeBpm => _metronomeBpm;
  int get metronomeBeatsPerMeasure => _metronomeBeatsPerMeasure;
  bool get metronomeAccentFirst => _metronomeAccentFirst;
  double get metronomeVolume => _metronomeVolume;
  bool get metronomeSoundEnabled => _metronomeSoundEnabled;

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
    _rootDirectories = (_prefs!.getStringList(_kRootDirs) ?? [])
        .map(_normPath)
        .where((d) => d.isNotEmpty)
        .toSet()
        .toList();
    final savedUserRootFlag = _prefs!.getBool(_kHasSelectedUserRoot) ?? false;
    final hasCustomRoot = _rootDirectories.any(
      (d) =>
          !d.endsWith('/Starter Scores') &&
          !d.endsWith('\\Starter Scores') &&
          d != 'Starter Scores',
    );
    _hasSelectedUserRootDirectory = savedUserRootFlag || hasCustomRoot;
    final rawLastRoot = _prefs!.getString(_kLastActiveRootDir);
    _lastActiveRootDirectory =
        (rawLastRoot == null || rawLastRoot.trim().isEmpty) ? null : _normPath(rawLastRoot);
    final rawLastBrowse = _prefs!.getString(_kLastBrowseDir);
    _lastBrowseDirectory =
        (rawLastBrowse == null || rawLastBrowse.trim().isEmpty) ? null : _normPath(rawLastBrowse);
    _libraryViewStyle = LibraryViewStyle.fromId(_prefs!.getString(_kLibraryViewStyle));
    _libraryColorTheme = LibraryColorTheme.fromId(_prefs!.getString(_kLibraryColorTheme));
    _themeNotifier.value = _libraryColorTheme;
    _recentFiles = (_prefs!.getStringList(_kRecentFiles) ?? [])
        .map(_normPath)
        .where((f) => f.isNotEmpty)
        .toList();
    _favoriteFiles = (_prefs!.getStringList(_kFavoriteFiles) ?? [])
        .map(_normPath)
        .where((f) => f.isNotEmpty)
        .toSet();
    final savedScheme = _prefs!.getString(_kSchemeId) ?? 'default';
    final isKnownBuiltIn = kBuiltInColorSchemes.any((s) => s.id == savedScheme);
    _activeSchemeId = (savedScheme == 'custom' || isKnownBuiltIn) ? savedScheme : 'default';
    _colorsEnabled = _prefs!.getBool(_kColorsEnabled) ?? true;
    _autoCenterByBarlines = _prefs!.getBool(_kAutoCenter) ?? true;
    _staveFocusMode = _prefs!.getBool(_kStaveFocusMode) ?? false;
    _halfPageTurn = _prefs!.getBool(_kHalfPageTurn) ?? false;
    _continuousScroll = _prefs!.getBool(_kContinuousScroll) ?? true;
    _horizontalStaveStrip = _prefs!.getBool(_kHorizontalStaveStrip) ?? false;
    _staveVerticalPadding = (_prefs!.getDouble(_kStaveVerticalPadding) ?? 0.35).clamp(0.0, 1.0);
    _showPlayedNoteBoxes = _prefs!.getBool(_kShowPlayedNoteBoxes) ?? true;
    _showPlayheadCursor = _prefs!.getBool(_kShowPlayheadCursor) ?? true;
    _showCursorDetectedNotes = _prefs!.getBool(_kShowCursorDetectedNotes) ?? false;
    _limitRecoveryToScreen = _prefs!.getBool(_kLimitRecoveryToScreen) ?? true;
    _twoPageSpreadOnTablet = _prefs!.getBool(_kTwoPageSpread) ?? true;
    _handIsolationMode = HandIsolationMode.fromId(_prefs!.getString(_kHandIsolationMode));
    _showMiniPiano = _prefs!.getBool(_kShowMiniPiano) ?? false;
    _showPianoNoteStrips = _prefs!.getBool(_kShowPianoNoteStrips) ?? false;
    _scorePlaybackBpm = (_prefs!.getInt(_kScorePlaybackBpm) ?? 100).clamp(30, 240);
    _showFingerings = _prefs!.getBool(_kShowFingerings) ?? true;
    _fingeringSize = FingeringSize.fromId(_prefs!.getString(_kFingeringSize));
    _fingeringNoteSnap = _prefs!.getBool(_kFingeringNoteSnap) ?? true;
    _metronomeBpm = (_prefs!.getInt(_kMetronomeBpm) ?? 100).clamp(30, 240);
    _metronomeBeatsPerMeasure = (_prefs!.getInt(_kMetronomeBeats) ?? 4).clamp(1, 12);
    _metronomeAccentFirst = _prefs!.getBool(_kMetronomeAccentFirst) ?? true;
    _metronomeVolume = (_prefs!.getDouble(_kMetronomeVolume) ?? 0.85).clamp(0.0, 1.0);
    _metronomeSoundEnabled = _prefs!.getBool(_kMetronomeSoundEnabled) ?? true;

    final rawLastPos = _prefs!.getString(_kScoreLastPositions);
    if (rawLastPos != null && rawLastPos.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawLastPos);
        if (decoded is Map<String, dynamic>) {
          final restored = <String, ScoreLastPosition>{};
          for (final entry in decoded.entries) {
            if (entry.value is Map<String, dynamic>) {
              try {
                final key = _normPath(entry.key);
                if (key.isEmpty) continue;
                restored[key] =
                    ScoreLastPosition.fromJson(entry.value as Map<String, dynamic>);
              } catch (_) {
                // Skip individual malformed entry without discarding valid positions.
              }
            }
          }
          _scoreLastPositions = restored;
        }
      } catch (_) {}
    }

    final rawCustom = _prefs!.getString(_kCustomColors);
    if (rawCustom != null && rawCustom.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawCustom);
        if (decoded is Map<String, dynamic>) {
          final restored = Map<String, Color>.from(kDefaultCheatMusicColors);
          for (final letter in kNoteLetters) {
            final argb = decoded[letter];
            if (argb is int) restored[letter] = Color(argb);
          }
          _customColors = restored;
        }
      } catch (_) {}
    }

    final rawSections = _prefs!.getString(_kSavedPracticeSections);
    if (rawSections != null && rawSections.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawSections);
        if (decoded is Map<String, dynamic>) {
          final restored = <String, List<PracticeSection>>{};
          for (final entry in decoded.entries) {
            if (entry.value is List) {
              final key = _normPath(entry.key);
              if (key.isEmpty) continue;
              final list = <PracticeSection>[];
              for (final item in entry.value as List) {
                if (item is Map<String, dynamic>) {
                  try {
                    list.add(PracticeSection.fromJson(item));
                  } catch (_) {
                    // Skip individual malformed section without discarding the rest.
                  }
                }
              }
              if (list.isNotEmpty) {
                restored[key] = list;
              }
            }
          }
          _savedPracticeSections = restored;
        }
      } catch (_) {}
    }
    _bumpLibraryRevision();
    notifyListeners();
  }

  Future<void> addRootDirectory(String path, {bool userSelected = true}) async {
    final normalized = _normPath(path);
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
      _bumpLibraryRevision();
      notifyListeners();
    }
  }

  Future<void> setLastOpenFolder({
    required String? rootDir,
    required String? browseDir,
  }) async {
    final nextRoot = rootDir == null || rootDir.trim().isEmpty ? null : _normPath(rootDir);
    final nextBrowse =
        browseDir == null || browseDir.trim().isEmpty ? null : _normPath(browseDir);
    if (_lastActiveRootDirectory == nextRoot && _lastBrowseDirectory == nextBrowse) {
      return;
    }
    _lastActiveRootDirectory = nextRoot;
    _lastBrowseDirectory = nextBrowse;
    if (_lastActiveRootDirectory == null) {
      await _prefs?.remove(_kLastActiveRootDir);
    } else {
      await _prefs?.setString(_kLastActiveRootDir, _lastActiveRootDirectory!);
    }
    if (_lastBrowseDirectory == null) {
      await _prefs?.remove(_kLastBrowseDir);
    } else {
      await _prefs?.setString(_kLastBrowseDir, _lastBrowseDirectory!);
    }
  }

  Future<void> removeRootDirectory(String path) async {
    final normalized = _normPath(path);
    _rootDirectories = _rootDirectories.where((d) => d != normalized).toList();
    await _prefs?.setStringList(_kRootDirs, _rootDirectories);
    if (_lastActiveRootDirectory == normalized) {
      _lastActiveRootDirectory = null;
      _lastBrowseDirectory = null;
      await _prefs?.remove(_kLastActiveRootDir);
      await _prefs?.remove(_kLastBrowseDir);
    }
    _bumpLibraryRevision();
    notifyListeners();
  }

  Future<void> setLibraryViewStyle(LibraryViewStyle style) async {
    if (_libraryViewStyle == style) return;
    _libraryViewStyle = style;
    await _prefs?.setString(_kLibraryViewStyle, style.id);
    _bumpLibraryRevision();
    notifyListeners();
  }

  Future<void> setLibraryColorTheme(LibraryColorTheme theme) async {
    if (_libraryColorTheme == theme) return;
    _libraryColorTheme = theme;
    _themeNotifier.value = theme;
    await _prefs?.setString(_kLibraryColorTheme, theme.id);
    _bumpLibraryRevision();
    notifyListeners();
  }

  Future<void> recordRecentFile(String path) async {
    final normalized = _normPath(path);
    if (normalized.isEmpty) return;
    _recentFiles = [normalized, ..._recentFiles.where((f) => f != normalized)].take(30).toList();
    await _prefs?.setStringList(_kRecentFiles, _recentFiles);
    _bumpLibraryRevision();
    notifyListeners();
  }

  bool isFavorite(String path) => _favoriteFiles.contains(_normPath(path));

  Future<void> toggleFavorite(String path) async {
    final normalized = _normPath(path);
    if (normalized.isEmpty) return;
    final next = Set<String>.from(_favoriteFiles);
    if (!next.add(normalized)) {
      next.remove(normalized);
    }
    _favoriteFiles = next;
    await _prefs?.setStringList(_kFavoriteFiles, _favoriteFiles.toList());
    _bumpLibraryRevision();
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

  Future<void> _persistLayoutModes() async {
    final epoch = ++_modeWriteEpoch;
    final prefs = _prefs;
    if (prefs == null) return;
    final stave = _staveFocusMode;
    final half = _halfPageTurn;
    final cont = _continuousScroll;
    final horiz = _horizontalStaveStrip;
    await prefs.setBool(_kStaveFocusMode, stave);
    if (epoch != _modeWriteEpoch) return;
    await prefs.setBool(_kHalfPageTurn, half);
    if (epoch != _modeWriteEpoch) return;
    await prefs.setBool(_kContinuousScroll, cont);
    if (epoch != _modeWriteEpoch) return;
    await prefs.setBool(_kHorizontalStaveStrip, horiz);
  }

  Future<void> setStaveFocusMode(bool enabled) async {
    if (_staveFocusMode == enabled) return;
    _staveFocusMode = enabled;
    if (enabled) {
      _continuousScroll = true;
      _horizontalStaveStrip = false;
    }
    notifyListeners();
    await _persistLayoutModes();
  }

  Future<void> setHalfPageTurn(bool enabled) async {
    if (_halfPageTurn == enabled) return;
    _halfPageTurn = enabled;
    if (enabled) {
      _continuousScroll = true;
      _horizontalStaveStrip = false;
    }
    notifyListeners();
    await _persistLayoutModes();
  }

  Future<void> setContinuousScroll(bool enabled) async {
    if (_continuousScroll == enabled) return;
    _continuousScroll = enabled;
    notifyListeners();
    await _persistLayoutModes();
  }

  Future<void> setHorizontalStaveStrip(bool enabled) async {
    if (_horizontalStaveStrip == enabled) return;
    _horizontalStaveStrip = enabled;
    if (enabled) {
      _staveFocusMode = false;
      _halfPageTurn = false;
    }
    notifyListeners();
    await _persistLayoutModes();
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

  bool get hasCustomColorOverrides => kNoteLetters.any(
        (l) => _customColors[l]?.toARGB32() != kDefaultCheatMusicColors[l]?.toARGB32(),
      );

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

  Future<void> resetCustomColors() async {
    _customColors = Map<String, Color>.from(kDefaultCheatMusicColors);
    await _prefs?.remove(_kCustomColors);
    notifyListeners();
  }

  List<PracticeSection> savedPracticeSectionsFor(String filePath) {
    final key = _normPath(filePath);
    return List.unmodifiable(_savedPracticeSections[key] ?? const []);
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
    final key = _normPath(filePath);
    if (key.isEmpty) return;
    final existing = List<PracticeSection>.from(_savedPracticeSections[key] ?? const []);
    final idx = existing.indexWhere((s) => s.id == section.id);
    if (idx >= 0) {
      existing[idx] = section;
    } else {
      existing.add(section);
    }
    _savedPracticeSections = {..._savedPracticeSections, key: existing};
    await _persistPracticeSections();
    notifyListeners();
  }

  Future<void> deletePracticeSection(String filePath, String sectionId) async {
    final key = _normPath(filePath);
    if (key.isEmpty) return;
    final existing = List<PracticeSection>.from(_savedPracticeSections[key] ?? const []);
    existing.removeWhere((s) => s.id == sectionId);
    final next = Map<String, List<PracticeSection>>.from(_savedPracticeSections);
    if (existing.isEmpty) {
      next.remove(key);
    } else {
      next[key] = existing;
    }
    _savedPracticeSections = next;
    await _persistPracticeSections();
    notifyListeners();
  }

  Future<void> renamePracticeSection(String filePath, String sectionId, String newName) async {
    final key = _normPath(filePath);
    final trimmed = newName.trim();
    if (key.isEmpty || trimmed.isEmpty) return;
    final existing = List<PracticeSection>.from(_savedPracticeSections[key] ?? const []);
    final idx = existing.indexWhere((s) => s.id == sectionId);
    if (idx < 0) return;
    existing[idx] = existing[idx].copyWith(name: trimmed);
    _savedPracticeSections = {..._savedPracticeSections, key: existing};
    await _persistPracticeSections();
    notifyListeners();
  }

  Future<void> setHandIsolationMode(HandIsolationMode mode) async {
    if (_handIsolationMode == mode) return;
    _handIsolationMode = mode;
    await _prefs?.setString(_kHandIsolationMode, mode.id);
    notifyListeners();
  }

  Future<void> setShowMiniPiano(bool enabled) async {
    if (_showMiniPiano == enabled) return;
    _showMiniPiano = enabled;
    await _prefs?.setBool(_kShowMiniPiano, enabled);
    notifyListeners();
  }

  Future<void> setShowPianoNoteStrips(bool enabled) async {
    if (_showPianoNoteStrips == enabled) return;
    _showPianoNoteStrips = enabled;
    await _prefs?.setBool(_kShowPianoNoteStrips, enabled);
    notifyListeners();
  }

  Future<void> setScorePlaybackBpm(int bpm) async {
    final clamped = bpm.clamp(30, 240);
    if (_scorePlaybackBpm == clamped) return;
    _scorePlaybackBpm = clamped;
    await _prefs?.setInt(_kScorePlaybackBpm, clamped);
    notifyListeners();
  }

  Future<void> setShowFingerings(bool enabled) async {
    if (_showFingerings == enabled) return;
    _showFingerings = enabled;
    await _prefs?.setBool(_kShowFingerings, enabled);
    notifyListeners();
  }

  Future<void> setFingeringSize(FingeringSize size) async {
    if (_fingeringSize == size) return;
    _fingeringSize = size;
    await _prefs?.setString(_kFingeringSize, size.id);
    notifyListeners();
  }

  Future<void> setFingeringNoteSnap(bool enabled) async {
    if (_fingeringNoteSnap == enabled) return;
    _fingeringNoteSnap = enabled;
    await _prefs?.setBool(_kFingeringNoteSnap, enabled);
    notifyListeners();
  }

  Future<void> setMetronomeBpm(int bpm) async {
    final clamped = bpm.clamp(30, 240);
    if (_metronomeBpm == clamped) return;
    _metronomeBpm = clamped;
    await _prefs?.setInt(_kMetronomeBpm, clamped);
    notifyListeners();
  }

  Future<void> setMetronomeBeatsPerMeasure(int beats) async {
    final clamped = beats.clamp(1, 12);
    if (_metronomeBeatsPerMeasure == clamped) return;
    _metronomeBeatsPerMeasure = clamped;
    await _prefs?.setInt(_kMetronomeBeats, clamped);
    notifyListeners();
  }

  Future<void> setMetronomeAccentFirst(bool accent) async {
    if (_metronomeAccentFirst == accent) return;
    _metronomeAccentFirst = accent;
    await _prefs?.setBool(_kMetronomeAccentFirst, accent);
    notifyListeners();
  }

  Future<void> setMetronomeVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    if ((_metronomeVolume - clamped).abs() < 0.005) return;
    _metronomeVolume = clamped;
    await _prefs?.setDouble(_kMetronomeVolume, clamped);
    notifyListeners();
  }

  Future<void> setMetronomeSoundEnabled(bool enabled) async {
    if (_metronomeSoundEnabled == enabled) return;
    _metronomeSoundEnabled = enabled;
    await _prefs?.setBool(_kMetronomeSoundEnabled, enabled);
    notifyListeners();
  }

  ScoreLastPosition? lastPositionFor(String filePath) =>
      _scoreLastPositions[_normPath(filePath)];

  Future<void> saveLastPosition(String filePath, ScoreLastPosition position) async {
    final key = _normPath(filePath);
    if (key.isEmpty) return;
    final stamped = position.updatedAtMs > 0
        ? position
        : position.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
    final next = Map<String, ScoreLastPosition>.from(_scoreLastPositions);
    next[key] = stamped;
    // Keep up to 200 most recently read scores to bound SharedPreferences size.
    if (next.length > 200) {
      final sorted = next.entries.toList()
        ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
      _scoreLastPositions = Map<String, ScoreLastPosition>.fromEntries(sorted.take(200));
    } else {
      _scoreLastPositions = next;
    }
    final encoded = jsonEncode(
      _scoreLastPositions.map((k, v) => MapEntry(k, v.toJson())),
    );
    await _prefs?.setString(_kScoreLastPositions, encoded);
  }
}
