import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../models/score_last_position.dart';
import '../services/library_service.dart';
import '../services/settings_service.dart';
import '../theme/app_colors.dart';
import '../widgets/score_switcher_sheet.dart';
import 'cmusic_reader_screen.dart';

/// View-only PDF sheet music reader (per spec: PDFs open in View Mode only).
class PdfReaderScreen extends StatefulWidget {
  final String filePath;
  final AppSettings settings;
  final List<String>? siblingPaths;

  const PdfReaderScreen({
    super.key,
    required this.filePath,
    required this.settings,
    this.siblingPaths,
  });

  @override
  State<PdfReaderScreen> createState() => _PdfReaderScreenState();
}

class _PdfReaderScreenState extends State<PdfReaderScreen> {
  final PdfViewerController _controller = PdfViewerController();
  final FocusNode _keyboardFocusNode = FocusNode();
  bool _hudVisible = true;
  bool _fullScreen = false;
  bool _restoringInitialPage = true;
  int _currentPage = 1;
  int? _scrubbingPage;
  int _pageCount = 0;
  List<String> _siblingPaths = const [];

  @override
  void initState() {
    super.initState();
    widget.settings.recordRecentFile(widget.filePath);
    final provided = widget.siblingPaths;
    if (provided != null && provided.isNotEmpty) {
      _siblingPaths = List<String>.unmodifiable(provided);
    } else {
      unawaited(_loadDirectorySiblings());
    }
  }

  Future<void> _loadDirectorySiblings() async {
    final dirPath = p.dirname(widget.filePath);
    if (dirPath.isEmpty || dirPath == '.') return;
    final items = await LibraryService.listDirectory(dirPath);
    final files = items
        .where((e) => e.type != LibraryItemType.folder)
        .map((e) => e.path)
        .toList();
    if (mounted && files.isNotEmpty) {
      setState(() => _siblingPaths = List<String>.unmodifiable(files));
    }
  }

  void _openScoreSwitcher() {
    if (_siblingPaths.length <= 1) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => ScoreSwitcherSheet(
        scorePaths: _siblingPaths,
        currentPath: widget.filePath,
        onSelectPath: _switchToScore,
      ),
    );
  }

  void _switchToScore(String path) {
    if (p.equals(path, widget.filePath) || !mounted) return;
    final ext = p.extension(path).toLowerCase();
    final Widget nextScreen = ext == '.cmusic'
        ? CmusicReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: _siblingPaths,
          )
        : PdfReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: _siblingPaths,
          );
    Navigator.of(context).pushReplacement(
      PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => nextScreen,
        transitionDuration: const Duration(milliseconds: 160),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  @override
  void dispose() {
    if (_pageCount > 0 && !_restoringInitialPage) {
      unawaited(
        widget.settings.saveLastPosition(
          widget.filePath,
          ScoreLastPosition(pageIndex: (_currentPage - 1).clamp(0, _pageCount - 1)),
        ),
      );
    }
    _keyboardFocusNode.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent || _pageCount <= 0) return;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.space) {
      if (_currentPage < _pageCount) {
        unawaited(_controller.goToPage(pageNumber: _currentPage + 1));
      }
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.pageUp) {
      if (_currentPage > 1) {
        unawaited(_controller.goToPage(pageNumber: _currentPage - 1));
      }
    } else if (key == LogicalKeyboardKey.escape && _fullScreen) {
      _setFullScreen(false);
    }
  }

  void _setFullScreen(bool enabled) {
    setState(() {
      _fullScreen = enabled;
      if (enabled) _hudVisible = false;
    });
    if (enabled) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  void _toggleHud() {
    setState(() => _hudVisible = !_hudVisible);
  }

  @override
  Widget build(BuildContext context) {
    final title = p.basenameWithoutExtension(widget.filePath);
    final chrome = ReaderChromeTheme.of(context);

    return KeyboardListener(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: Scaffold(
        backgroundColor: chrome.canvasBackground,
        body: Stack(
          children: [
            PdfViewer.file(
              widget.filePath,
              controller: _controller,
              params: PdfViewerParams(
                backgroundColor: chrome.canvasBackground,
                onGeneralTap: (context, controller, details) {
                  if (details.type == PdfViewerGeneralTapType.tap) {
                    _toggleHud();
                    return true;
                  }
                  return false;
                },
                onViewerReady: (document, controller) {
                  if (!mounted) return;
                  final total = document.pages.length;
                  final saved = widget.settings.lastPositionFor(widget.filePath);
                  final savedPage = saved != null && total > 0
                      ? (saved.pageIndex + 1).clamp(1, total)
                      : null;
                  setState(() {
                    _pageCount = total;
                    _currentPage = savedPage ?? (controller.pageNumber ?? 1);
                  });
                  if (savedPage != null && savedPage > 1) {
                    unawaited(
                      controller.goToPage(pageNumber: savedPage).whenComplete(() {
                        if (mounted) _restoringInitialPage = false;
                      }),
                    );
                  } else {
                    _restoringInitialPage = false;
                  }
                },
                onPageChanged: (pageNumber) {
                  if (!mounted || pageNumber == null) return;
                  if (_restoringInitialPage) return;
                  setState(() => _currentPage = pageNumber);
                  if (_pageCount > 0) {
                    unawaited(
                      widget.settings.saveLastPosition(
                        widget.filePath,
                        ScoreLastPosition(pageIndex: (pageNumber - 1).clamp(0, _pageCount - 1)),
                      ),
                    );
                  }
                },
              ),
            ),

          // Top HUD bar (View-only badge, no Edit/Add controls)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_hudVisible,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                offset: _hudVisible ? Offset.zero : const Offset(0, -1.05),
                child: Container(
                  decoration: BoxDecoration(
                    color: chrome.barBackgroundSoft,
                    border: Border(
                      bottom: BorderSide(color: chrome.border),
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: 'Back to Library',
                            icon: Icon(Icons.arrow_back_rounded, color: chrome.foreground),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                          Expanded(
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: _siblingPaths.length > 1 ? _openScoreSwitcher : null,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: chrome.foreground,
                                                fontWeight: FontWeight.w600,
                                                fontSize: 15,
                                                height: 1.25,
                                              ),
                                            ),
                                          ),
                                          if (_siblingPaths.length > 1) ...[
                                            const SizedBox(width: 2),
                                            Icon(
                                              Icons.arrow_drop_down_rounded,
                                              color: chrome.foregroundMuted,
                                              size: 18,
                                            ),
                                          ],
                                        ],
                                      ),
                                      Text(
                                        _pageCount > 0
                                            ? '$_pageCount page${_pageCount == 1 ? '' : 's'} • PDF (View Only)'
                                            : 'PDF (View Only)',
                                        style: TextStyle(
                                          color: chrome.foregroundMuted,
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: _fullScreen ? 'Exit Full Screen' : 'Full Screen',
                            icon: Icon(
                              _fullScreen
                                  ? Icons.fullscreen_exit_rounded
                                  : Icons.fullscreen_rounded,
                              color: chrome.foreground,
                            ),
                            onPressed: () => _setFullScreen(!_fullScreen),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Bottom HUD page scrubber
          if (_pageCount > 0)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: IgnorePointer(
                ignoring: !_hudVisible,
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                  offset: _hudVisible ? Offset.zero : const Offset(0, 1.05),
                  child: Container(
                    decoration: BoxDecoration(
                      color: chrome.barBackgroundSoft,
                      border: Border(
                        top: BorderSide(color: chrome.border),
                      ),
                    ),
                    child: SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        child: _buildBottomScrubber(context),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      ),
    );
  }

  Widget _buildBottomScrubber(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final isCompact = MediaQuery.sizeOf(context).width < 460;
    final prevBtn = IconButton(
      visualDensity: VisualDensity.compact,
      icon: Icon(Icons.chevron_left_rounded, color: chrome.foreground),
      onPressed: _currentPage > 1
          ? () => _controller.goToPage(pageNumber: _currentPage - 1)
          : null,
    );
    final nextBtn = IconButton(
      visualDensity: VisualDensity.compact,
      icon: Icon(Icons.chevron_right_rounded, color: chrome.foreground),
      onPressed: _currentPage < _pageCount
          ? () => _controller.goToPage(pageNumber: _currentPage + 1)
          : null,
    );
    final displayedPage = _scrubbingPage ?? _currentPage;
    final pageText = Text(
      'Page $displayedPage of $_pageCount',
      style: TextStyle(
        color: chrome.foreground,
        fontWeight: FontWeight.w500,
        fontSize: 13,
      ),
    );
    final slider = _pageCount > 1
        ? Slider(
            value: displayedPage.toDouble().clamp(1, _pageCount.toDouble()),
            min: 1,
            max: _pageCount.toDouble(),
            divisions: _pageCount - 1,
            label: '$displayedPage',
            onChanged: (v) => setState(() => _scrubbingPage = v.round()),
            onChangeEnd: (v) {
              final target = v.round();
              setState(() {
                _scrubbingPage = null;
                _currentPage = target;
              });
              unawaited(_controller.goToPage(pageNumber: target));
            },
          )
        : const SizedBox.shrink();

    if (isCompact) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              prevBtn,
              Expanded(child: slider),
              nextBtn,
            ],
          ),
          pageText,
        ],
      );
    }

    return Row(
      children: [
        prevBtn,
        pageText,
        Expanded(child: slider),
        nextBtn,
      ],
    );
  }
}
