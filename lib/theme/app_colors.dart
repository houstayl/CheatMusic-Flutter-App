import 'package:material_ui/material_ui.dart';

/// Centralized CheatMusic dark-theme surfaces, reader chrome, and semantic accent tokens.
abstract final class AppColors {
  // Brand / Material seed
  static const Color brandSeed = Color(0xFF019788);

  // Core dark surfaces
  static const Color scaffoldBackground = Color(0xFF111317);
  static const Color surfaceBase = Color(0xFF14171C);
  static const Color appBarBackground = Color(0xFF16191F);

  // Reader canvas & HUD chrome
  static const Color readerCanvas = Color(0xFF14161A);
  static const Color readerHudBar = Color(0xEB181B20);
  static const Color readerHudBarSoft = Color(0xE6181B20);
  static const Color readerInspectorRail = Color(0xF2181B20);
  static const Color readerInspectorSheet = Color(0xF5181B20);
  static const Color readerOverlayBar = Color(0xB8151A22);

  // Translucent scrims for transparent overlay controls (recording / audio sync / listening pill)
  static const Color overlayPill = Color(0x80141A22);
  static const Color overlayPillSubtle = Color(0x66141A22);
  static const Color overlayPillMedium = Color(0x78141A22);
  static const Color overlayPillStrong = Color(0x8C141A22);
  static const Color overlayTrackInactive = Color(0x55141A22);
  static const Color overlayChipSelected = Color(0x991C3B47);

  // Semantic accents
  static const Color accentCyan = Color(0xFF00E5FF);
  static const Color accentGreen = Color(0xFF00E676);
  static const Color accentGreenSoft = Color(0xFF69F0AE);
  static const Color accentAmber = Color(0xFFFFB74D);
  static const Color accentYellow = Color(0xFFFFCA28);
  static const Color accentRed = Color(0xFFFF5252);
  static const Color accentRedSoft = Color(0xFFFF6B6B);
  static const Color accentRecordStop = Color(0xCCE53935);
  static const Color accentFlagFill = Color(0x99261E10);

  // File-type & library badges
  static const Color badgeCmusic = Color(0xFF4DB6AC);
  static const Color badgePdf = Color(0xFFE57373);
  static const Color badgeFavorite = Color(0xFFFFD54F);
}

/// Selectable File Menu / App UI color schemes.
enum LibraryColorTheme {
  midnightTeal(
    id: 'midnight_teal',
    label: 'Midnight Teal',
    description: 'Classic CheatMusic dark obsidian with teal accents',
    brightness: Brightness.dark,
    seedColor: Color(0xFF019788),
    scaffoldBackground: Color(0xFF111317),
    surfaceBase: Color(0xFF14171C),
    appBarBackground: Color(0xFF16191F),
  ),
  concertGold(
    id: 'concert_gold',
    label: 'Concert Gold',
    description: 'Warm concert-hall charcoal with antique gold accents',
    brightness: Brightness.dark,
    seedColor: Color(0xFFD9A441),
    scaffoldBackground: Color(0xFF14120F),
    surfaceBase: Color(0xFF191612),
    appBarBackground: Color(0xFF1C1814),
  ),
  oceanIndigo(
    id: 'ocean_indigo',
    label: 'Ocean Indigo',
    description: 'Deep twilight navy with crisp sapphire accents',
    brightness: Brightness.dark,
    seedColor: Color(0xFF4F8CFF),
    scaffoldBackground: Color(0xFF0E131E),
    surfaceBase: Color(0xFF121826),
    appBarBackground: Color(0xFF151C2C),
  ),
  royalPlum(
    id: 'royal_plum',
    label: 'Royal Plum',
    description: 'Rich velvet charcoal with violet accents',
    brightness: Brightness.dark,
    seedColor: Color(0xFFA86BFF),
    scaffoldBackground: Color(0xFF15111B),
    surfaceBase: Color(0xFF1A1522),
    appBarBackground: Color(0xFF1E1828),
  ),
  forestEmerald(
    id: 'forest_emerald',
    label: 'Forest Emerald',
    description: 'Deep pine slate with vivid emerald highlights',
    brightness: Brightness.dark,
    seedColor: Color(0xFF10B981),
    scaffoldBackground: Color(0xFF0E1613),
    surfaceBase: Color(0xFF121C18),
    appBarBackground: Color(0xFF15201B),
  ),
  crimsonVelvet(
    id: 'crimson_velvet',
    label: 'Crimson Velvet',
    description: 'Stage-curtain charcoal with warm ruby accents',
    brightness: Brightness.dark,
    seedColor: Color(0xFFE5486A),
    scaffoldBackground: Color(0xFF191114),
    surfaceBase: Color(0xFF201519),
    appBarBackground: Color(0xFF24181D),
  ),
  ivoryPaper(
    id: 'ivory_paper',
    label: 'Ivory Paper',
    description: 'Bright daylight sheet-paper light theme',
    brightness: Brightness.light,
    seedColor: Color(0xFF01796F),
    scaffoldBackground: Color(0xFFF6F4EE),
    surfaceBase: Color(0xFFFAF8F3),
    appBarBackground: Color(0xFFEEECE4),
  );

  final String id;
  final String label;
  final String description;
  final Brightness brightness;
  final Color seedColor;
  final Color scaffoldBackground;
  final Color surfaceBase;
  final Color appBarBackground;

  const LibraryColorTheme({
    required this.id,
    required this.label,
    required this.description,
    required this.brightness,
    required this.seedColor,
    required this.scaffoldBackground,
    required this.surfaceBase,
    required this.appBarBackground,
  });

  static final Map<LibraryColorTheme, ThemeData> _themeCache = {};

  ThemeData toThemeData() {
    return _themeCache.putIfAbsent(this, () {
      final scheme = ColorScheme.fromSeed(
        seedColor: seedColor,
        brightness: brightness,
        surface: surfaceBase,
      );
      return ThemeData(
        useMaterial3: true,
        brightness: brightness,
        colorScheme: scheme,
        scaffoldBackgroundColor: scaffoldBackground,
        appBarTheme: AppBarTheme(
          backgroundColor: appBarBackground,
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        cardTheme: CardThemeData(
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );
    });
  }

  static LibraryColorTheme fromId(String? raw) {
    for (final t in values) {
      if (t.id == raw) return t;
    }
    return LibraryColorTheme.midnightTeal;
  }
}

/// Theme-aware chrome tokens for reader HUD bars, inspectors, toolbars, and banners.
///
/// Adapts seamlessly to all [LibraryColorTheme] presets (including the light Ivory Paper
/// theme) while keeping floating transparent scrims legible over bright sheet music.
class ReaderChromeTheme {
  final bool isLight;
  final Color canvasBackground;
  final Color barBackground;
  final Color barBackgroundSoft;
  final Color inspectorBackground;
  final Color overlayBarBackground;
  final Color border;
  final Color foreground;
  final Color foregroundMuted;
  final Color foregroundDisabled;
  final Color subtleSurface;
  final Color accent;
  final Color followAccent;
  final Color successAccent;
  final Color warningAccent;
  final Color dangerAccent;
  final Color onAccent;
  final Color shadow;

  const ReaderChromeTheme({
    required this.isLight,
    required this.canvasBackground,
    required this.barBackground,
    required this.barBackgroundSoft,
    required this.inspectorBackground,
    required this.overlayBarBackground,
    required this.border,
    required this.foreground,
    required this.foregroundMuted,
    required this.foregroundDisabled,
    required this.subtleSurface,
    required this.accent,
    required this.followAccent,
    required this.successAccent,
    required this.warningAccent,
    required this.dangerAccent,
    required this.onAccent,
    required this.shadow,
  });

  factory ReaderChromeTheme.of(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isLight = theme.brightness == Brightness.light;

    if (isLight) {
      return ReaderChromeTheme(
        isLight: true,
        canvasBackground: theme.scaffoldBackgroundColor,
        barBackground: scheme.surface.withValues(alpha: 0.96),
        barBackgroundSoft: scheme.surface.withValues(alpha: 0.94),
        inspectorBackground: scheme.surface.withValues(alpha: 0.98),
        overlayBarBackground: scheme.surfaceContainerLow.withValues(alpha: 0.95),
        border: scheme.outlineVariant.withValues(alpha: 0.72),
        foreground: scheme.onSurface,
        foregroundMuted: scheme.onSurfaceVariant,
        foregroundDisabled: scheme.onSurface.withValues(alpha: 0.28),
        subtleSurface: scheme.surfaceContainerHighest.withValues(alpha: 0.75),
        accent: scheme.primary,
        followAccent: scheme.primary,
        successAccent: const Color(0xFF0F8A4B),
        warningAccent: const Color(0xFFB86B00),
        dangerAccent: const Color(0xFFC62828),
        onAccent: scheme.onPrimary,
        shadow: Colors.black.withValues(alpha: 0.16),
      );
    }

    final barBase = theme.appBarTheme.backgroundColor ?? AppColors.readerHudBar;
    return ReaderChromeTheme(
      isLight: false,
      canvasBackground: Color.alphaBlend(
        scheme.primary.withValues(alpha: 0.02),
        theme.scaffoldBackgroundColor,
      ),
      barBackground: barBase.withValues(alpha: 0.94),
      barBackgroundSoft: barBase.withValues(alpha: 0.90),
      inspectorBackground: barBase.withValues(alpha: 0.96),
      overlayBarBackground: barBase.withValues(alpha: 0.86),
      border: Colors.white.withValues(alpha: 0.10),
      foreground: Colors.white,
      foregroundMuted: Colors.white.withValues(alpha: 0.68),
      foregroundDisabled: Colors.white24,
      subtleSurface: Colors.white.withValues(alpha: 0.10),
      accent: scheme.primary,
      followAccent: scheme.primary,
      successAccent: AppColors.accentGreen,
      warningAccent: AppColors.accentAmber,
      dangerAccent: AppColors.accentRedSoft,
      onAccent: scheme.onPrimary,
      shadow: Colors.black54,
    );
  }
}
