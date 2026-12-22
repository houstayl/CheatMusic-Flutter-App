import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Official CheatMusic community & custom conversion links + native URL launcher.
class ExternalLinkService {
  static const String patreonUrl =
      'https://patreon.com/CheatMusic?utm_medium=unknown&utm_source=join_link&utm_campaign=creatorshare_creator&utm_content=copyLink';
  static const String customConversionUrl =
      'https://cheatmusic.org/products/custom-conversion';

  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/links');

  /// Open [url] in the system browser, falling back to copying the URL to clipboard.
  static Future<bool> openUrl(BuildContext context, String url) async {
    bool opened = false;
    try {
      if (Platform.isAndroid) {
        final res = await _channel.invokeMethod<bool>('openUrl', {'url': url});
        opened = res == true;
      } else if (Platform.isLinux) {
        final res = await Process.run('xdg-open', [url]);
        opened = res.exitCode == 0;
      } else if (Platform.isMacOS) {
        final res = await Process.run('open', [url]);
        opened = res.exitCode == 0;
      } else if (Platform.isWindows) {
        final res = await Process.run('cmd', ['/c', 'start', '', url]);
        opened = res.exitCode == 0;
      }
    } catch (_) {
      opened = false;
    }

    if (!opened && context.mounted) {
      await Clipboard.setData(ClipboardData(text: url));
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

  /// Show a modal bottom sheet featuring CheatMusic's Patreon & Custom Conversion links.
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

/// Reusable card list linking to CheatMusic Patreon and Custom Sheet Conversion.
class CheatMusicLinksSection extends StatelessWidget {
  final bool showDragHandle;
  final bool compact;

  const CheatMusicLinksSection({
    super.key,
    this.showDragHandle = false,
    this.compact = false,
  });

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
          icon: Icons.favorite_rounded,
          iconColor: const Color(0xFFFF6B6B),
          title: 'Support CheatMusic on Patreon',
          subtitle: 'Get access to scores, updates, and support development',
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
      ],
    );
  }
}

class _LinkCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final String url;
  final bool compact;

  const _LinkCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.url,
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
        onTap: () => ExternalLinkService.openUrl(context, url),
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
                Icons.open_in_new_rounded,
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
