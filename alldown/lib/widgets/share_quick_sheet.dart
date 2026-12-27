import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/app_settings.dart';
import '../models/download_task.dart';
import '../providers/download_queue_provider.dart';
import '../providers/settings_provider.dart';
import '../services/haptic_service.dart';
import '../services/metadata_fetcher_service.dart';
import '../theme/app_colors.dart';

/// A quick-share bottom sheet that lets the user pick a quality preset
/// and immediately queue a download when sharing a link into AllDown.
class ShareQuickSheet extends ConsumerStatefulWidget {
  const ShareQuickSheet({
    super.key,
    required this.sharedUrl,
    this.onStarted,
  });

  final String sharedUrl;
  final VoidCallback? onStarted;

  static Future<void> show(
    BuildContext context,
    String sharedUrl, {
    VoidCallback? onStarted,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: AppColors.surfaceContainer,
      barrierColor: Colors.black.withValues(alpha: 0.6),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (_) => Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          MediaQuery.of(context).viewInsets.bottom + 24,
        ),
        child: ShareQuickSheet(sharedUrl: sharedUrl, onStarted: onStarted),
      ),
    );
  }

  @override
  ConsumerState<ShareQuickSheet> createState() => _ShareQuickSheetState();
}

class _ShareQuickSheetState extends ConsumerState<ShareQuickSheet>
    with SingleTickerProviderStateMixin {
  static const List<_QualityPreset> _presets = [
    _QualityPreset(
      label: '4K 2160p',
      format: 'MP4',
      resolution: '4K 2160p',
      sizeFormatted: '4K UHD',
    ),
    _QualityPreset(
      label: '1080p FHD',
      format: 'MP4',
      resolution: '1080p',
      sizeFormatted: 'Full HD',
    ),
    _QualityPreset(
      label: '720p HD',
      format: 'MP4',
      resolution: '720p',
      sizeFormatted: 'HD',
    ),
    _QualityPreset(
      label: 'Audio 320k',
      format: 'M4A',
      resolution: '320 kbps',
      sizeFormatted: 'Audio HQ',
      isAudio: true,
    ),
  ];

  late final AnimationController _pulseController;
  _QualityPreset _selected = _presets[1];

  String _cleanUrl = '';
  bool _loading = true;
  String? _title;
  String? _author;
  String? _duration;
  String? _thumbnailUrl;
  String _platform = 'Web';

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);

    _cleanUrl = _extractUrl(widget.sharedUrl);
    if (_cleanUrl.isEmpty) {
      _loading = false;
      return;
    }
    _fetch();
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  Future<void> _fetch() async {
    try {
      final metadata = await MetadataFetcherService.fetchMediaInfo(_cleanUrl);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _title = metadata.title;
        _author = metadata.channel;
        _duration = metadata.duration;
        _thumbnailUrl = metadata.thumbnailUrl;
        _platform = metadata.platform;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _title = 'Shared Media';
        _platform = 'Web';
      });
    }
  }

  static String _extractUrl(String text) {
    final match = RegExp(r'https?://[^\s<>")]+').firstMatch(text);
    if (match == null) return '';
    return match.group(0)!.replaceAll(RegExp(r'[,;]+$'), '');
  }

  bool get _isHr => ref.watch(settingsProvider).language == AppLanguage.hr;

  void _startDownload() {
    final preset = _selected;
    final task = DownloadTask(
      id: 'share_${DateTime.now().millisecondsSinceEpoch}',
      title: (_title?.isEmpty ?? true) ? _platform : _title!,
      url: _cleanUrl,
      thumbnailUrl: _thumbnailUrl ?? '',
      duration: _duration ?? '',
      format: preset.format,
      resolution: preset.resolution,
      sizeFormatted: preset.sizeFormatted,
      isAudio: preset.isAudio,
      platform: _platform,
    );

    ref.read(downloadQueueProvider.notifier).addTask(task);
    HapticService.medium();
    Navigator.of(context).pop();
    widget.onStarted?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = ref.watch(settingsProvider).isDarkMode;
    final theme = Theme.of(context);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _HeaderCard(
          title: _title ?? _cleanUrl,
          author: _author ?? '',
          duration: _duration ?? '',
          thumbnailUrl: _thumbnailUrl ?? '',
          platform: _platform,
          loading: _loading,
          pulse: _pulseController,
          isDark: isDark,
        ),
        const SizedBox(height: 18),
        Text(
          _isHr ? 'BRZI ODABIR KVALITETE' : 'QUICK QUALITY PRESET',
          style: theme.textTheme.labelMedium?.copyWith(
            color: AppColors.textMuted,
            letterSpacing: 1.1,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _presets.map((preset) {
            final selected = preset == _selected;
            return _QualityTile(
              preset: preset,
              selected: selected,
              isDark: isDark,
              onTap: () {
                HapticService.light();
                setState(() => _selected = preset);
              },
            );
          }).toList(),
        ),
        const SizedBox(height: 18),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.black,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
            ),
            onPressed: _cleanUrl.isEmpty ? null : _startDownload,
            icon: const Icon(Icons.download_rounded),
            label: Text(
              _isHr ? 'Preuzmi sada' : 'Download Now',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
          ),
        ),
      ],
    );
  }
}

class _QualityPreset {
  const _QualityPreset({
    required this.label,
    required this.format,
    required this.resolution,
    required this.sizeFormatted,
    this.isAudio = false,
  });

  final String label;
  final String format;
  final String resolution;
  final String sizeFormatted;
  final bool isAudio;
}

class _HeaderCard extends StatelessWidget {
  const _HeaderCard({
    required this.title,
    required this.author,
    required this.duration,
    required this.thumbnailUrl,
    required this.platform,
    required this.loading,
    required this.pulse,
    required this.isDark,
  });

  final String title;
  final String author;
  final String duration;
  final String thumbnailUrl;
  final String platform;
  final bool loading;
  final AnimationController pulse;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isDark ? AppColors.surfaceContainerHigh : Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.stroke),
      ),
      child: Row(
        children: [
          loading
              ? AnimatedBuilder(
                  animation: pulse,
                  builder: (_, _) => Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(14),
                      color: AppColors.stroke.withValues(alpha: 0.3 + pulse.value * 0.3),
                    ),
                  ),
                )
              : _Thumbnail(url: thumbnailUrl),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  loading ? 'Resolving media...' : title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppColors.onSurface,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: AppColors.primary.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        platform,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        [author, duration].where((e) => e.isNotEmpty).join(' • '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Thumbnail extends StatelessWidget {
  const _Thumbnail({required this.url});
  final String url;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 64,
      height: 64,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.stroke),
        image: url.isEmpty
            ? null
            : DecorationImage(image: NetworkImage(url), fit: BoxFit.cover),
      ),
      child: url.isEmpty
          ? Icon(Icons.play_circle_outline, color: AppColors.primary, size: 28)
          : null,
    );
  }
}

class _QualityTile extends StatelessWidget {
  const _QualityTile({
    required this.preset,
    required this.selected,
    required this.isDark,
    required this.onTap,
  });

  final _QualityPreset preset;
  final bool selected;
  final bool isDark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ChoiceChip(
      label: Text(preset.label),
      selected: selected,
      onSelected: (_) => onTap(),
      showCheckmark: false,
      backgroundColor: isDark ? AppColors.surfaceContainerHigh : Colors.white,
      selectedColor: AppColors.primary.withValues(alpha: 0.18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      side: BorderSide(
        color: selected ? AppColors.primary : AppColors.stroke,
        width: selected ? 1.5 : 1,
      ),
      labelStyle: TextStyle(
        fontWeight: FontWeight.w600,
        color: selected ? AppColors.primary : AppColors.onSurface,
      ),
    );
  }
}
