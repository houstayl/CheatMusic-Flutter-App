import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'screens/library_screen.dart';
import 'services/settings_service.dart';
import 'services/starter_scores_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = AppSettings();
  await settings.load();
  runApp(CheatMusicApp(settings: settings));
  // Extract bundled starter scores asynchronously after first frame so cold start
  // never blocks on 30+ MB of disk I/O.
  unawaited(StarterScoresService.ensureInstalled(settings));
}

class CheatMusicApp extends StatelessWidget {
  final AppSettings settings;

  const CheatMusicApp({super.key, required this.settings});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: settings.themeNotifier,
      builder: (context, activeTheme, _) {
        final themeData = activeTheme.toThemeData();
        return MaterialApp(
          title: 'CheatMusic',
          debugShowCheckedModeBanner: false,
          themeMode: activeTheme.brightness == Brightness.light
              ? ThemeMode.light
              : ThemeMode.dark,
          theme: themeData,
          darkTheme: themeData,
          home: LibraryScreen(settings: settings),
        );
      },
    );
  }
}
