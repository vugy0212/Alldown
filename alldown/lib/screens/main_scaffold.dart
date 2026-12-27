import 'dart:async';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../l10n/l10n.dart';
import '../models/media_item.dart';
import '../providers/download_queue_provider.dart';
import '../providers/media_library_provider.dart';
import '../providers/quick_download_provider.dart';
import '../providers/settings_provider.dart';
import '../theme/app_colors.dart';
import '../services/haptic_service.dart';
import '../widgets/custom_header.dart';
import '../widgets/mini_player_bar.dart';
import '../widgets/share_quick_sheet.dart';
import 'home_screen.dart';
import 'queue_screen.dart';
import 'library_screen.dart';
import 'settings_screen.dart';

class MainScaffold extends ConsumerStatefulWidget {
  const MainScaffold({super.key});

  @override
  ConsumerState<MainScaffold> createState() => _MainScaffoldState();
}

class _MainScaffoldState extends ConsumerState<MainScaffold> {
  int _currentIndex = 0;
  bool _isDragging = false;
  StreamSubscription<String>? _shareSubscription;

  List<Widget> get _screens => [
    HomeScreen(
      onOpenSettings: () => setState(() => _currentIndex = 3),
    ),
    const QueueScreen(),
    const LibraryScreen(),
    const SettingsScreen(),
  ];

  @override
  void initState() {
    super.initState();
    _initSharedUrlListener();
  }

  void _initSharedUrlListener() {
    final nativeService = ref.read(nativeDownloaderServiceProvider);
    
    // Check initial launch intent
    nativeService.getInitialSharedUrl().then((url) {
      if (url != null && url.isNotEmpty) {
        _handleSharedUrl(url);
      }
    });

    // Listen for subsequent shared URLs
    _shareSubscription = nativeService.onUrlShared.listen((url) {
      _handleSharedUrl(url);
    });
  }

  void _handleSharedUrl(String url) {
    ref.read(quickDownloadProvider.notifier).setUrl(url);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ShareQuickSheet.show(
        context,
        url,
        onStarted: () {
          if (mounted) {
            setState(() => _currentIndex = 1);
          }
        },
      );
    });
  }

  @override
  void dispose() {
    _shareSubscription?.cancel();
    super.dispose();
  }

  Future<void> _handleDroppedItems(DropDoneDetails details) async {
    const audioExtensions = {'mp3', 'm4a', 'flac', 'wav', 'ogg', 'aac', 'opus'};
    const videoExtensions = {'mp4', 'mkv', 'webm', 'mov', 'avi'};

    for (final file in details.files) {
      final path = file.path;

      if (path.startsWith('http://') || path.startsWith('https://')) {
        if (!mounted) return;
        ShareQuickSheet.show(
          context,
          path,
          onStarted: () {
            if (mounted) setState(() => _currentIndex = 1);
          },
        );
        return;
      }

      if (path.toLowerCase().endsWith('.url')) {
        try {
          final contents = await File(path).readAsString();
          final match = RegExp(r'URL=(https?://[^\r\n]+)', caseSensitive: false).firstMatch(contents);
          final url = match?.group(1)?.trim();
          if (url != null && url.isNotEmpty) {
            if (!mounted) return;
            ShareQuickSheet.show(
              context,
              url,
              onStarted: () {
                if (mounted) setState(() => _currentIndex = 1);
              },
            );
            return;
          }
        } catch (_) {}
      }

      final mediaFile = File(path);
      if (!mediaFile.existsSync()) continue;

      final fileName = path.replaceAll('\\', '/').split('/').last;
      final ext = fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';
      final isAudio = audioExtensions.contains(ext);
      final isVideo = videoExtensions.contains(ext);
      if (!isAudio && !isVideo) continue;

      final title = ext.isEmpty
          ? fileName
          : fileName.substring(0, fileName.length - ext.length - 1);
      final sizeMb = mediaFile.lengthSync() / (1024 * 1024);

      final item = MediaItem(
        id: 'drop_${DateTime.now().millisecondsSinceEpoch}',
        title: title,
        channel: 'Local File',
        duration: 'Local',
        thumbnailUrl: '',
        localPath: file.path,
        format: ext.toUpperCase(),
        resolution: isAudio ? 'Audio' : 'Video',
        sizeFormatted: '${sizeMb.toStringAsFixed(2)} MB',
        completedDateFormatted: 'Dropped Just Now',
        isAudio: isAudio,
        platform: 'Desktop',
      );

      ref.read(mediaLibraryProvider.notifier).addItem(item);
      if (!mounted) return;
      setState(() => _currentIndex = 2);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Added "$title" to Library')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final activeQueueCount = ref.watch(downloadQueueProvider.notifier).activeCount;
    final settings = ref.watch(settingsProvider);
    final isDark = settings.isDarkMode;
    final l10n = L10n(settings.language);
    final isWide = MediaQuery.sizeOf(context).width > 800;

    final subtitles = [
      l10n.quickDownload,
      l10n.transfersQueue,
      l10n.mediaLibrary,
      l10n.appSettings,
    ];

    final mainContent = IndexedStack(
      index: _currentIndex,
      children: _screens,
    );

    return DropTarget(
      onDragEntered: (_) => setState(() => _isDragging = true),
      onDragExited: (_) => setState(() => _isDragging = false),
      onDragDone: (details) {
        setState(() => _isDragging = false);
        _handleDroppedItems(details);
      },
      child: Stack(
        children: [
          Scaffold(
            backgroundColor: isDark ? AppColors.background : const Color(0xFFF3F4F8),
            appBar: CustomHeader(
              subtitle: subtitles[_currentIndex],
              onSettingsTap: () {
                HapticService.light();
                setState(() => _currentIndex = 3);
              },
            ),
            body: isWide
                ? Row(
                    children: [
                      NavigationRail(
                        selectedIndex: _currentIndex,
                        onDestinationSelected: (idx) {
                          if (_currentIndex != idx) {
                            HapticService.selection();
                            setState(() => _currentIndex = idx);
                          }
                        },
                        backgroundColor: isDark
                            ? AppColors.surfaceContainerLow
                            : Colors.white,
                        indicatorColor: isDark
                            ? AppColors.primaryContainer.withValues(alpha: 0.35)
                            : AppColors.primaryContainer.withValues(alpha: 0.45),
                        labelType: NavigationRailLabelType.all,
                        selectedIconTheme: IconThemeData(
                          color: isDark ? AppColors.primaryFixed : AppColors.primaryAccent,
                        ),
                        unselectedIconTheme: IconThemeData(
                          color: isDark ? AppColors.onSurfaceVariant : const Color(0xFF64748B),
                        ),
                        selectedLabelTextStyle: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: isDark ? AppColors.primaryFixed : AppColors.primaryAccent,
                        ),
                        unselectedLabelTextStyle: TextStyle(
                          fontSize: 11,
                          color: isDark ? AppColors.onSurfaceVariant : const Color(0xFF64748B),
                        ),
                        destinations: [
                          NavigationRailDestination(
                            icon: const Icon(Icons.download_rounded),
                            label: Text(l10n.navDown),
                          ),
                          NavigationRailDestination(
                            icon: Badge(
                              isLabelVisible: activeQueueCount > 0,
                              label: Text('$activeQueueCount'),
                              child: const Icon(Icons.sync_alt_rounded),
                            ),
                            label: Text(l10n.navQueue),
                          ),
                          NavigationRailDestination(
                            icon: const Icon(Icons.video_library_rounded),
                            label: Text(l10n.navLibrary),
                          ),
                          NavigationRailDestination(
                            icon: const Icon(Icons.settings_rounded),
                            label: Text(l10n.navSettings),
                          ),
                        ],
                      ),
                      VerticalDivider(
                        width: 1,
                        thickness: 1,
                        color: isDark ? AppColors.stroke : const Color(0xFFE2E8F0),
                      ),
                      Expanded(child: mainContent),
                    ],
                  )
                : mainContent,
            bottomNavigationBar: isWide
                ? const MiniPlayerBar()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const MiniPlayerBar(),
                      Container(
                        decoration: BoxDecoration(
                          color: isDark
                              ? AppColors.surfaceContainerLow.withValues(alpha: 0.95)
                              : Colors.white.withValues(alpha: 0.98),
                          border: Border(
                            top: BorderSide(
                              color: isDark ? AppColors.stroke : const Color(0xFFE2E8F0),
                              width: 1,
                            ),
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: isDark ? 0.5 : 0.06),
                              blurRadius: 16,
                              offset: const Offset(0, -2),
                            ),
                          ],
                        ),
                        child: SafeArea(
                          top: false,
                          child: SizedBox(
                            height: 64,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceAround,
                              children: [
                                _buildNavItem(
                                  index: 0,
                                  icon: Icons.download_rounded,
                                  label: l10n.navDown,
                                  isSelected: _currentIndex == 0,
                                  isDark: isDark,
                                ),
                                _buildNavItem(
                                  index: 1,
                                  icon: Icons.sync_alt_rounded,
                                  label: l10n.navQueue,
                                  badgeCount: activeQueueCount,
                                  isSelected: _currentIndex == 1,
                                  isDark: isDark,
                                ),
                                _buildNavItem(
                                  index: 2,
                                  icon: Icons.video_library_rounded,
                                  label: l10n.navLibrary,
                                  isSelected: _currentIndex == 2,
                                  isDark: isDark,
                                ),
                                _buildNavItem(
                                  index: 3,
                                  icon: Icons.settings_rounded,
                                  label: l10n.navSettings,
                                  isSelected: _currentIndex == 3,
                                  isDark: isDark,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
          if (_isDragging)
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  color: Colors.black.withValues(alpha: 0.65),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: AppColors.primary, width: 2),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.file_download_rounded, size: 48, color: AppColors.primary),
                          const SizedBox(height: 12),
                          Text(
                            'Drop link or media file here',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: AppColors.onSurface,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildNavItem({
    required int index,
    required IconData icon,
    required String label,
    int? badgeCount,
    required bool isSelected,
    required bool isDark,
  }) {
    final activeColor = isDark ? AppColors.primaryFixed : AppColors.primaryAccent;
    final inactiveColor = isDark ? AppColors.onSurfaceVariant : const Color(0xFF64748B);

    return InkWell(
      onTap: () {
        if (_currentIndex != index) {
          HapticService.selection();
          setState(() => _currentIndex = index);
        }
      },
      borderRadius: BorderRadius.circular(16),
      child: Container(
        width: 64,
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: 44,
                  height: 28,
                  decoration: BoxDecoration(
                    color: isSelected
                        ? (isDark
                            ? AppColors.primaryContainer.withValues(alpha: 0.3)
                            : AppColors.primaryContainer.withValues(alpha: 0.5))
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(
                    icon,
                    size: 20,
                    color: isSelected ? activeColor : inactiveColor,
                  ),
                ),
                if (badgeCount != null && badgeCount > 0)
                  Positioned(
                    top: -2,
                    right: -2,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: AppColors.secondaryContainer,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isDark ? AppColors.surfaceContainerLow : Colors.white,
                          width: 2,
                        ),
                      ),
                      child: Text(
                        '$badgeCount',
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          color: AppColors.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                color: isSelected ? activeColor : inactiveColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

