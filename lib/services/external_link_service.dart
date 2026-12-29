import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../screens/composers_store_screen.dart';

/// Official CheatMusic community & custom conversion links + native URL launcher.
class ExternalLinkService {
  static const String websiteUrl = 'https://cheatmusic.org';
  static const String patreonUrl =
      'https://patreon.com/CheatMusic?utm_medium=unknown&utm_source=join_link&utm_campaign=creatorshare_creator&utm_content=copyLink';
  static const String customConversionUrl =
      'https://cheatmusic.org/products/custom-conversion';
  static const String sightReadingTrainerUrl =
      'https://cheatmusic.org/pages/sight-reading-trainer';

  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/links');

  /// Validate that [url] is a well-formed `http` or `https` URL with a non-empty host
  /// and no control/whitespace characters, returning the normalized URL string or `null`.
  static String? validateWebUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return null;
    if (RegExp(r'[\x00-\x1F\x7F\s]').hasMatch(trimmed)) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return null;
    if (uri.host.isEmpty) return null;
    return uri.toString();
  }

  /// Open [url] in the system browser, falling back to copying the URL to clipboard.
  static Future<bool> openUrl(BuildContext context, String url) async {
    final safeUrl = validateWebUrl(url);
    bool opened = false;
    if (safeUrl != null) {
      try {
        if (Platform.isAndroid) {
          final res = await _channel.invokeMethod<bool>('openUrl', {'url': safeUrl});
          opened = res == true;
        } else if (Platform.isLinux) {
          await Process.start(
            'xdg-open',
            [safeUrl],
            mode: ProcessStartMode.detached,
          );
          opened = true;
        } else if (Platform.isMacOS) {
          await Process.start(
            'open',
            [safeUrl],
            mode: ProcessStartMode.detached,
          );
          opened = true;
        } else if (Platform.isWindows) {
          // Use rundll32 directly rather than cmd /c start to avoid shell
          // metacharacter (&, |, ^, %) command injection and broken query URLs.
          await Process.start(
            'rundll32.exe',
            ['url.dll,FileProtocolHandler', safeUrl],
            mode: ProcessStartMode.detached,
          );
          opened = true;
        }
      } catch (_) {
        opened = false;
      }
    }

    if (!opened && context.mounted) {
      await Clipboard.setData(ClipboardData(text: safeUrl ?? url));
      if (context.mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open browser — link copied to clipboard.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
    return opened;
  }

  /// Show a modal bottom sheet featuring CheatMusic's Composers Store, website, Patreon & Custom Conversion links.
  static void showLinksSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(ctx).height * 0.75,
          ),
          child: const SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20, 14, 20, 24),
            child: CheatMusicLinksSection(showDragHandle: true),
          ),
        ),
      ),
    );
  }
}

/// Reusable card list linking to the Composers Store, CheatMusic website, Patreon, Custom Conversion, and Sight Reading Trainer.
class CheatMusicLinksSection extends StatelessWidget {
  final bool showDragHandle;
  final bool compact;

  const CheatMusicLinksSection({
    super.key,
    this.showDragHandle = false,
    this.compact = false,
  });

  void _openComposersStore(BuildContext context) {
    final nav = Navigator.of(context);
    if (showDragHandle && nav.canPop()) {
      nav.pop();
    }
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => const ComposersStoreScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showDragHandle)
          Center(
            child: Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        Text(
          'CheatMusic Community',
          style: (compact ? theme.textTheme.titleSmall : theme.textTheme.titleMedium)
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        _LinkCard(
          icon: Icons.storefront_rounded,
          iconColor: const Color(0xFFBA68C8),
          title: 'Composers Store',
          subtitle: 'Browse composer .cmusic bundles on cheatmusic.org',
          trailingIcon: Icons.chevron_right_rounded,
          onTap: () => _openComposersStore(context),
          compact: compact,
        ),
        const SizedBox(height: 8),
        _LinkCard(
          icon: Icons.open_in_browser_rounded,
          iconColor: const Color(0xFF40C4FF),
          title: 'Convert your sheet music using free and open source software',
          subtitle: 'cheatmusic.org',
          url: ExternalLinkService.websiteUrl,
          compact: compact,
        ),
        const SizedBox(height: 8),
        _LinkCard(
          icon: Icons.favorite_rounded,
          iconColor: const Color(0xFFFF6B6B),
          title: 'Subscribe to my Patreon for lower rates on converting your sheet music',
          subtitle: 'patreon.com/CheatMusic',
          url: ExternalLinkService.patreonUrl,
          compact: compact,
        ),
        const SizedBox(height: 8),
        _LinkCard(
          icon: Icons.auto_fix_high_rounded,
          iconColor: const Color(0xFF4DB6AC),
          title: 'Request a Custom Conversion',
          subtitle: 'Have your own sheet music converted at cheatmusic.org',
          url: ExternalLinkService.customConversionUrl,
          compact: compact,
        ),
        const SizedBox(height: 8),
        _LinkCard(
          icon: Icons.piano_rounded,
          iconColor: const Color(0xFFFFB74D),
          title: 'Try the Sight Reading Trainer',
          subtitle: 'cheatmusic.org/pages/sight-reading-trainer',
          url: ExternalLinkService.sightReadingTrainerUrl,
          compact: compact,
        ),
      ],
    );
  }
}

class _LinkCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final String? url;
  final VoidCallback? onTap;
  final IconData trailingIcon;
  final bool compact;

  const _LinkCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    this.url,
    this.onTap,
    this.trailingIcon = Icons.open_in_new_rounded,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: InkWell(
        onTap: onTap ?? (url != null ? () => ExternalLinkService.openUrl(context, url!) : null),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 14,
            vertical: compact ? 10 : 12,
          ),
          child: Row(
            children: [
              Container(
                width: compact ? 34 : 38,
                height: compact ? 34 : 38,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: iconColor, size: compact ? 18 : 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                trailingIcon,
                size: 18,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
