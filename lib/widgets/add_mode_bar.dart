import 'package:material_ui/material_ui.dart';

import '../theme/app_colors.dart';

enum AddCategory { note, accidental }

/// Minimal Add Mode tool strip (Note: Quarter/Half/Whole or Accidental: ♭♭/♭/♮/♯/♯♯).
class AddModeBar extends StatelessWidget {
  final AddCategory category;
  final String noteType;
  final String accidentalType;
  final ValueChanged<AddCategory> onCategoryChanged;
  final ValueChanged<String> onNoteTypeChanged;
  final ValueChanged<String> onAccidentalTypeChanged;

  const AddModeBar({
    super.key,
    required this.category,
    required this.noteType,
    required this.accidentalType,
    required this.onCategoryChanged,
    required this.onNoteTypeChanged,
    required this.onAccidentalTypeChanged,
  });

  @override
  Widget build(BuildContext context) {
    const noteTypes = [
      ('quarter', 'Quarter'),
      ('half', 'Half'),
      ('whole', 'Whole'),
    ];
    const accTypes = [
      ('double_flat', '♭♭'),
      ('flat', '♭'),
      ('natural', '♮'),
      ('sharp', '♯'),
      ('double_sharp', '♯♯'),
    ];

    final chrome = ReaderChromeTheme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: chrome.barBackground,
        border: Border(
          bottom: BorderSide(color: chrome.border),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            SegmentedButton<AddCategory>(
              showSelectedIcon: false,
              style: const ButtonStyle(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              segments: const [
                ButtonSegment(value: AddCategory.note, label: Text('Note')),
                ButtonSegment(value: AddCategory.accidental, label: Text('Accidental')),
              ],
              selected: {category},
              onSelectionChanged: (s) => onCategoryChanged(s.first),
            ),
            const SizedBox(width: 12),
            if (category == AddCategory.note)
              ...noteTypes.map((opt) {
                final selected = noteType == opt.$1;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(opt.$2, style: const TextStyle(fontSize: 12)),
                    selected: selected,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => onNoteTypeChanged(opt.$1),
                  ),
                );
              })
            else
              ...accTypes.map((opt) {
                final selected = accidentalType == opt.$1;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(opt.$2, style: const TextStyle(fontSize: 14)),
                    selected: selected,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => onAccidentalTypeChanged(opt.$1),
                  ),
                );
              }),
            const SizedBox(width: 8),
            Text(
              'Drag to draw • 2 fingers to zoom',
              style: TextStyle(
                color: chrome.foregroundMuted,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
