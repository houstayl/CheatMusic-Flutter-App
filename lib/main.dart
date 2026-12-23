import 'package:material_ui/material_ui.dart';

import 'screens/library_screen.dart';
import 'services/settings_service.dart';
import 'services/starter_scores_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = AppSettings();
  await settings.load();
  await StarterScoresService.ensureInstalled(settings);
  runApp(CheatMusicApp(settings: settings));
}

class CheatMusicApp extends StatelessWidget {
  final AppSettings settings;

  const CheatMusicApp({super.key, required this.settings});

  @override
  Widget build(BuildContext context) {
    final darkScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF019788),
      brightness: Brightness.dark,
      surface: const Color(0xFF14171C),
    );

    return MaterialApp(
      title: 'CheatMusic',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: darkScheme,
        scaffoldBackgroundColor: const Color(0xFF111317),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF16191F),
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        cardTheme: CardThemeData(
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      ),
      home: LibraryScreen(settings: settings),
    );
  }
}
