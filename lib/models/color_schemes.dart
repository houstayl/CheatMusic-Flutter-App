import 'package:material_ui/material_ui.dart';

/// Ordered musical note letters.
const List<String> kNoteLetters = ['a', 'b', 'c', 'd', 'e', 'f', 'g'];

/// Named note color scheme for CheatMusic rendering.
class ColorSchemePreset {
  final String id;
  final String name;
  final String description;
  final Map<String, Color> colors;

  const ColorSchemePreset({
    required this.id,
    required this.name,
    required this.description,
    required this.colors,
  });

  Color colorForLetter(String letter) {
    return colors[letter.toLowerCase()] ?? const Color(0xFF222222);
  }
}

/// Converts OpenCV BGR `[b, g, r]` into a Flutter RGB [Color].
Color bgrToColor(List<int> bgr) {
  if (bgr.length < 3) return const Color(0xFF000000);
  return Color.fromARGB(255, bgr[2].clamp(0, 255), bgr[1].clamp(0, 255), bgr[0].clamp(0, 255));
}

/// Exact RGB equivalents of CheatMusic's default BGR palette (`colors.txt`):
/// a=(182,58,103) b=(160,66,216) c=(62,47,246) d=(41,152,254)
/// e=(1,224,255)  f=(52,202,119) g=(136,151,1)
const Map<String, Color> kDefaultCheatMusicColors = {
  'a': Color(0xFF673AB6), // Purple
  'b': Color(0xFFD842A0), // Magenta
  'c': Color(0xFFF62F3E), // Red
  'd': Color(0xFFFE9829), // Orange
  'e': Color(0xFFFFE001), // Yellow
  'f': Color(0xFF77CA34), // Green
  'g': Color(0xFF019788), // Teal
};

const List<ColorSchemePreset> kBuiltInColorSchemes = [
  ColorSchemePreset(
    id: 'default',
    name: 'Default',
    description: 'Standard CheatMusic A–G color palette',
    colors: kDefaultCheatMusicColors,
  ),
];
