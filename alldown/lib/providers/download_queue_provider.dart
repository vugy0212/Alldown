import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import '../models/app_settings.dart';
import '../models/download_task.dart';
import '../models/media_item.dart';
import '../services/metadata_fetcher_service.dart';
import '../services/native_downloader_service.dart';
import '../services/remote_rules_service.dart';
import '../services/storage_service.dart';
import '../services/video_editor_service.dart';
import 'settings_provider.dart';
import 'media_library_provider.dart';

final nativeDownloaderServiceProvider = Provider<NativeDownloaderService>((ref) {
  return NativeDownloaderService();
});

final downloadQueueProvider = StateNotifierProvider<DownloadQueueNotifier, List<DownloadTask>>((ref) {
  final storage = ref.watch(storageServiceProvider);
  final nativeService = ref.watch(nativeDownloaderServiceProvider);
  return DownloadQueueNotifier(storage, nativeService, ref);
});

class _ActiveDownloadJob {
  StreamSubscription<List<int>>? subscription;
  IOSink? fileSink;
  YoutubeExplode? yt;
  http.Client? httpClient;
  String? filePath;
  bool isCancelled = false;

  Future<void> cancelAndClean({bool deleteFile = false}) async {
    isCancelled = true;
    await subscription?.cancel();
    await fileSink?.flush();
    await fileSink?.close();
    yt?.close();
    httpClient?.close();
    if (deleteFile && filePath != null) {
      final f = File(filePath!);
      if (f.existsSync()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
  }
}

class DownloadQueueNotifier extends StateNotifier<List<DownloadTask>> {
  final StorageService _storage;
  final NativeDownloaderService _nativeService;
  final Ref _ref;
  final Map<String, _ActiveDownloadJob> _activeJobs = {};
  final Map<String, int> _retryCounts = {};

  DownloadQueueNotifier(this._storage, this._nativeService, this._ref)
      : super(_storage.loadQueue());

  int get activeCount => state.where((t) => t.status == DownloadStatus.active || t.status == DownloadStatus.converting).length;
  int get queuedCount => state.where((t) => t.status == DownloadStatus.queued).length;
  int get completedCount => state.where((t) => t.status == DownloadStatus.completed).length;
  int get pausedCount => state.where((t) => t.status == DownloadStatus.paused).length;

  double get aggregateSpeed {
    double sum = 0.0;
    for (final task in state) {
      if (task.status == DownloadStatus.active || task.status == DownloadStatus.converting) {
        final raw = task.speed.replaceAll(' MB/s', '').replaceAll(' KB/s', '');
        final val = double.tryParse(raw) ?? 0.0;
        if (task.speed.contains('KB/s')) {
          sum += val / 1024.0;
        } else {
          sum += val;
        }
      }
    }
    return sum;
  }

  static String _sanitizeFileName(String input) {
    final cleaned = input
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'media_${DateTime.now().millisecondsSinceEpoch}';
    return cleaned.length > 80 ? cleaned.substring(0, 80).trim() : cleaned;
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    final mb = bytes / (1024 * 1024);
    if (mb >= 1024) {
      return '${(mb / 1024).toStringAsFixed(2)} GB';
    }
    if (mb < 1.0) {
      final kb = bytes / 1024;
      return '${kb.toStringAsFixed(0)} KB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  void addTask(DownloadTask task) {
    final maxConcurrent = _ref.read(settingsProvider).maxConcurrentDownloads;
    final shouldQueue = activeCount >= maxConcurrent;
    final initialTask = shouldQueue
        ? task.copyWith(status: DownloadStatus.queued, speed: "Queued", eta: "Waiting slot")
        : task.copyWith(status: DownloadStatus.active, speed: "Connecting...", eta: "Starting...");

    state = [initialTask, ...state];
    _storage.saveQueue(state);

    if (!shouldQueue) {
      _startRealDownload(initialTask);
    }
  }

  Future<http.StreamedResponse> _sendConfiguredRequest(
    http.Client client,
    String url,
    AppSettings settings, {
    Map<String, String>? extraHeaders,
    int? rangeStartBytes,
  }) {
    final req = http.Request('GET', Uri.parse(url));
    req.headers['User-Agent'] = settings.resolvedUserAgent;
    if (settings.cookiesActive && settings.cookiesHeader.isNotEmpty) {
      req.headers['Cookie'] = settings.cookiesHeader;
    }
    if (rangeStartBytes != null && rangeStartBytes > 0) {
      req.headers['Range'] = 'bytes=$rangeStartBytes-';
    }
    if (extraHeaders != null) {
      req.headers.addAll(extraHeaders);
    }
    return client
        .send(req)
        .timeout(Duration(seconds: settings.connectionTimeout.clamp(5, 120)));
  }

  Future<void> _startRealDownload(DownloadTask task) async {
    await _activeJobs.remove(task.id)?.cancelAndClean();

    final settings = _ref.read(settingsProvider);

    // Enforce Wi-Fi Only setting
    if (settings.wifiOnly) {
      final onWifi = await _nativeService.isWifiConnected();
      if (!onWifi) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            status: DownloadStatus.paused,
            speed: "0.0 MB/s",
            eta: "Waiting for Wi-Fi connection",
          ),
        );
        if (activeCount == 0) {
          _nativeService.stopForegroundService();
        }
        return;
      }
    }

    final job = _ActiveDownloadJob();
    _activeJobs[task.id] = job;

    _nativeService.startForegroundService(title: task.title);

    try {
      final subFolder = task.isAudio ? 'Music' : 'Videos';
      final configuredDir = AppSettings.normalizeDirectoryPath(settings.downloadDirectory);
      Directory targetDir;
      bool isCustom = false;

      if (configuredDir.isNotEmpty && !configuredDir.startsWith('/storage/emulated/0/Download/AllDown')) {
        targetDir = Directory('$configuredDir/$subFolder');
        try {
          if (!targetDir.existsSync()) {
            targetDir.createSync(recursive: true);
          }
          isCustom = true;
        } catch (_) {
          final baseDir = (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
              ? (await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory())
              : await getApplicationDocumentsDirectory();
          targetDir = Directory('${baseDir.path}/AllDown/$subFolder');
          if (!targetDir.existsSync()) {
            targetDir.createSync(recursive: true);
          }
        }
      } else {
        final baseDir = (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
            ? (await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory())
            : await getApplicationDocumentsDirectory();
        targetDir = Directory('${baseDir.path}/AllDown/$subFolder');
        if (!targetDir.existsSync()) {
          targetDir.createSync(recursive: true);
        }
      }

      final ytId = MetadataFetcherService.extractYouTubeId(task.url);
      final twitterId = MetadataFetcherService.extractTwitterStatusId(task.url);
      final isTikTok = MetadataFetcherService.isTikTokUrl(task.url);
      final isFacebook = MetadataFetcherService.isFacebookUrl(task.url);
      final isInstagram = MetadataFetcherService.isInstagramUrl(task.url);
      final isStreamable = MetadataFetcherService.isStreamableUrl(task.url);
      final isDirectMedia = MetadataFetcherService.isDirectMediaUrl(task.url);

      Stream<List<int>> byteStream;
      int totalBytes = 0;
      String actualResolution = task.resolution;
      String actualFormat = task.isAudio
          ? (settings.audioCodec == AudioCodec.opus
              ? 'OPUS'
              : 'M4A')
          : (settings.autoRemuxToMp4 ? 'MP4' : settings.videoContainer.toUpperCase());
      String ext = actualFormat.toLowerCase();
      String realDuration = task.duration;
      String realTitle = task.title;
      String realChannel = task.platform;
      String realThumb = task.thumbnailUrl;
      String realPlatform = task.platform;

      final partPath = '${targetDir.path}/.part_${task.id}.tmp';
      final partFile = File(partPath);
      final existingPartBytes = partFile.existsSync() ? partFile.lengthSync() : 0;
      int resumeOffsetBytes = 0;
      bool appendMode = false;

      if (ytId != null) {
        final yt = YoutubeExplode();
        job.yt = yt;

        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting YouTube stream...",
            eta: "Connecting...",
            progress: 0.02,
          ),
        );

        if (realTitle.startsWith('YouTube Video') || realTitle == 'Media Download') {
          try {
            final video = await yt.videos.get(ytId).timeout(const Duration(seconds: 4));
            realTitle = video.title;
            realChannel = video.author;
            realDuration = MetadataFetcherService.formatDuration(video.duration);
            realThumb = 'https://i.ytimg.com/vi/$ytId/hqdefault.jpg';
            realPlatform = 'YouTube';
          } catch (_) {}
        }

        // Primary: VISIONOS InnerTube + visitorData resolver (bypasses PO-token / 403 on Android/IOS clients)
        final visionData = await _resolveYouTubeVisionOs(ytId);
        if (visionData != null) {
          if ((visionData['title'] as String?)?.isNotEmpty == true &&
              (realTitle.startsWith('YouTube Video') || realTitle == 'Media Download')) {
            realTitle = visionData['title'] as String;
          }
          if ((visionData['author'] as String?)?.isNotEmpty == true) {
            realChannel = visionData['author'] as String;
          }
          final durSec = visionData['duration'] as int? ?? 0;
          if (durSec > 0) {
            realDuration = MetadataFetcherService.formatDuration(Duration(seconds: durSec));
          }
          realThumb = 'https://i.ytimg.com/vi/$ytId/hqdefault.jpg';
          realPlatform = 'YouTube';

          final audioList = visionData['audios'] as List<Map<String, dynamic>>;
          final videoList = visionData['videos'] as List<Map<String, dynamic>>;

          if (task.isAudio && audioList.isNotEmpty) {
            final preferWebm = settings.audioCodec == AudioCodec.opus;
            final filtered = audioList.where((a) {
              final mime = (a['mime'] as String).toLowerCase();
              return preferWebm ? mime.contains('webm') : mime.contains('mp4');
            }).toList();
            final candidates = filtered.isNotEmpty ? filtered : audioList;
            candidates.sort((a, b) => (a['bitrate'] as int).compareTo(b['bitrate'] as int));

            final reqRes = task.resolution.toLowerCase();
            Map<String, dynamic> chosen;
            if (reqRes.contains('128') && candidates.isNotEmpty) {
              chosen = candidates.first;
            } else if (reqRes.contains('192') && candidates.length > 1) {
              chosen = candidates[candidates.length ~/ 2];
            } else {
              chosen = candidates.last;
            }

            final kbps = ((chosen['bitrate'] as int) / 1000).round();
            actualResolution = '${kbps > 0 ? kbps : 128} kbps';
            actualFormat = (chosen['mime'] as String).contains('webm') ? 'OPUS' : 'M4A';
            ext = actualFormat.toLowerCase();

            final client = http.Client();
            job.httpClient = client;
            final resp = await _sendConfiguredRequest(
              client,
              chosen['url'] as String,
              settings,
              rangeStartBytes: existingPartBytes,
              extraHeaders: {
                'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15',
              },
            );
            if (resp.statusCode < 400) {
              if (resp.statusCode == 206 && existingPartBytes > 0) {
                appendMode = true;
                resumeOffsetBytes = existingPartBytes;
                totalBytes = existingPartBytes + (resp.contentLength ?? 0);
              } else {
                totalBytes = resp.contentLength ?? (chosen['contentLength'] as int? ?? 0);
              }
              byteStream = resp.stream;
              // Skip YoutubeExplode manifest
              final safeName = _sanitizeFileName(realTitle);
              final savePath = '${targetDir.path}/${safeName}_${DateTime.now().millisecondsSinceEpoch}.$ext';
              job.filePath = partPath;
              final sink = partFile.openWrite(mode: appendMode ? FileMode.append : FileMode.write);
              job.fileSink = sink;
              final totalFormatted = totalBytes > 0 ? _formatBytes(totalBytes) : task.totalBytes;

              _updateTask(
                task.id,
                (t) => t.copyWith(
                  title: realTitle,
                  thumbnailUrl: realThumb,
                  duration: realDuration,
                  resolution: actualResolution,
                  format: actualFormat,
                  platform: realPlatform,
                  sizeFormatted: totalFormatted,
                  totalBytes: totalFormatted,
                  status: DownloadStatus.active,
                ),
              );

              int receivedBytes = resumeOffsetBytes;
              int sessionReceivedBytes = 0;
              final stopwatch = Stopwatch()..start();
              int lastUpdateMs = 0;
              final doneCompleter = Completer<void>();

              job.subscription = byteStream.listen(
                (chunk) {
                  sink.add(chunk);
                  receivedBytes += chunk.length;
                  sessionReceivedBytes += chunk.length;
                  final nowMs = stopwatch.elapsedMilliseconds;
                  if (nowMs - lastUpdateMs >= 350 || (totalBytes > 0 && receivedBytes >= totalBytes)) {
                    lastUpdateMs = nowMs;
                    final prog = totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.01, 0.99) : 0.5;
                    final elapsedSec = (nowMs / 1000.0).clamp(0.1, 86400.0);
                    final bytesPerSec = sessionReceivedBytes / elapsedSec;
                    final mbPerSec = bytesPerSec / (1024 * 1024);
                    final speedStr = mbPerSec >= 0.1
                        ? '${mbPerSec.toStringAsFixed(1)} MB/s'
                        : '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
                    String etaStr = 'Downloading...';
                    if (totalBytes > 0 && bytesPerSec > 0) {
                      final remSec = ((totalBytes - receivedBytes) / bytesPerSec).round().clamp(0, 3599);
                      etaStr = '${(remSec ~/ 60).toString().padLeft(2, '0')}:${(remSec % 60).toString().padLeft(2, '0')} remaining';
                    }
                    _nativeService.updateNotificationProgress(
                      title: realTitle,
                      progress: (prog * 100).toInt(),
                      speed: speedStr,
                      eta: etaStr,
                    );
                    _updateTask(
                      task.id,
                      (t) => t.copyWith(
                        progress: prog,
                        downloadedBytes: _formatBytes(receivedBytes),
                        totalBytes: totalFormatted,
                        speed: speedStr,
                        eta: etaStr,
                      ),
                    );
                  }
                },
                onDone: () async {
                  await sink.flush();
                  await sink.close();
                  job.yt?.close();
                  job.httpClient?.close();
                  _activeJobs.remove(task.id);
                  final file = File(savePath);
                  if (partFile.existsSync()) {
                    try { partFile.renameSync(savePath); } catch (_) { partFile.copySync(savePath); try { partFile.deleteSync(); } catch (_) {} }
                  }
                  final finalSize = file.existsSync() ? file.lengthSync() : receivedBytes;
                  final finalSizeStr = _formatBytes(finalSize);
                  if (!isCustom && Platform.isAndroid) {
                    try {
                      final platformDirName = settings.organizeByPlatform ? '/YouTube' : '';
                      final pubDir = Directory('/storage/emulated/0/Download/AllDown/$subFolder$platformDirName');
                      if (!pubDir.existsSync()) pubDir.createSync(recursive: true);
                      file.copySync('${pubDir.path}/$safeName.$ext');
                    } catch (_) {}
                  }
                  _updateTask(
                    task.id,
                    (t) => t.copyWith(
                      progress: 1.0,
                      status: DownloadStatus.completed,
                      downloadedBytes: finalSizeStr,
                      totalBytes: finalSizeStr,
                      sizeFormatted: finalSizeStr,
                      speed: '0.0 MB/s',
                      eta: 'Completed',
                    ),
                  );
                  _ref.read(mediaLibraryProvider.notifier).addItem(
                    MediaItem(
                      id: 'lib_${task.id}',
                      title: realTitle,
                      channel: realChannel,
                      duration: realDuration,
                      thumbnailUrl: realThumb,
                      localPath: savePath,
                      format: actualFormat,
                      resolution: actualResolution,
                      sizeFormatted: finalSizeStr,
                      completedDateFormatted: 'Completed Just Now',
                      isAudio: true,
                      platform: 'YouTube',
                    ),
                  );
                  _retryCounts.remove(task.id);
                  if (settings.notifyOnComplete) {
                    _nativeService.showCompletionNotification(title: realTitle);
                  }
                  _promoteNextQueued();
                  if (activeCount == 0) _nativeService.stopForegroundService();
                  if (!doneCompleter.isCompleted) doneCompleter.complete();
                },
                onError: (e) async {
                  if (!doneCompleter.isCompleted) doneCompleter.completeError(e);
                },
                cancelOnError: true,
              );
              await doneCompleter.future;
              return;
            }
          } else if (!task.isAudio && videoList.isNotEmpty && audioList.isNotEmpty) {
            final targetRes = task.resolution.toLowerCase();
            int maxHeight = 2160;
            if (settings.maxResolution == MaxResolution.res480p || targetRes.contains('480')) {
              maxHeight = 480;
            } else if (settings.maxResolution == MaxResolution.res720p || targetRes.contains('720')) {
              maxHeight = 720;
            } else if (targetRes.contains('1080')) {
              maxHeight = 1080;
            }

            final eligible = videoList.where((v) => (v['height'] as int) <= maxHeight).toList();
            final pool = eligible.isNotEmpty ? eligible : videoList;
            pool.sort((a, b) {
              final hCmp = (a['height'] as int).compareTo(b['height'] as int);
              if (hCmp != 0) return hCmp;
              final aMp4 = (a['mime'] as String).contains('mp4') ? 1 : 0;
              final bMp4 = (b['mime'] as String).contains('mp4') ? 1 : 0;
              if (aMp4 != bMp4) return aMp4.compareTo(bMp4);
              return (a['bitrate'] as int).compareTo(b['bitrate'] as int);
            });
            final chosenVideo = pool.last;

            final mp4Audios = audioList.where((a) => (a['mime'] as String).contains('mp4')).toList()
              ..sort((a, b) => (a['bitrate'] as int).compareTo(b['bitrate'] as int));
            final chosenAudio = mp4Audios.isNotEmpty ? mp4Audios.last : audioList.last;

            final vHeaders = {
              'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15',
            };
            final vUrl = chosenVideo['url'] as String;
            final aUrl = chosenAudio['url'] as String;
            int vTotal = chosenVideo['contentLength'] as int? ?? 0;
            int aTotal = chosenAudio['contentLength'] as int? ?? 0;

            final probeClient = http.Client();
            try {
              if (vTotal <= 0) {
                final vh = await probeClient.head(Uri.parse(vUrl), headers: vHeaders).timeout(const Duration(seconds: 6));
                vTotal = int.tryParse(vh.headers['content-length'] ?? '') ?? 0;
              }
              if (aTotal <= 0) {
                final ah = await probeClient.head(Uri.parse(aUrl), headers: vHeaders).timeout(const Duration(seconds: 6));
                aTotal = int.tryParse(ah.headers['content-length'] ?? '') ?? 0;
              }
            } catch (_) {
            } finally {
              probeClient.close();
            }

            if (vTotal > 0 && aTotal > 0) {
              final safeName = _sanitizeFileName(realTitle);
              final vMime = (chosenVideo['mime'] as String).toLowerCase();
              final aMime = (chosenAudio['mime'] as String).toLowerCase();
              final vExt = vMime.contains('webm') ? 'webm' : 'mp4';
              final aExt = aMime.contains('webm') ? 'webm' : 'm4a';
              final vTemp = File('${targetDir.path}/.mux_v_${task.id}.$vExt');
              final aTemp = File('${targetDir.path}/.mux_a_${task.id}.$aExt');
              final outPath = '${targetDir.path}/${safeName}_${DateTime.now().millisecondsSinceEpoch}.mp4';
              final combinedTotal = vTotal + aTotal;
              final totalFormatted = _formatBytes(combinedTotal);
              final resLabel = chosenVideo['quality'] as String? ?? '${chosenVideo['height']}p';

              _updateTask(
                task.id,
                (t) => t.copyWith(
                  title: realTitle,
                  thumbnailUrl: realThumb,
                  duration: realDuration,
                  resolution: resLabel,
                  format: 'MP4',
                  platform: 'YouTube',
                  sizeFormatted: totalFormatted,
                  totalBytes: totalFormatted,
                  status: DownloadStatus.active,
                ),
              );

              int receivedCombined = 0;
              final sw = Stopwatch()..start();
              int lastUiMs = 0;

              void onChunkProgress(int deltaBytes) {
                receivedCombined += deltaBytes;
                final nowMs = sw.elapsedMilliseconds;
                if (nowMs - lastUiMs >= 300 || receivedCombined >= combinedTotal) {
                  lastUiMs = nowMs;
                  final prog = (receivedCombined / combinedTotal * 0.90).clamp(0.02, 0.90);
                  final elapsedSec = (nowMs / 1000.0).clamp(0.1, 86400.0);
                  final bytesPerSec = receivedCombined / elapsedSec;
                  final mbPerSec = bytesPerSec / (1024 * 1024);
                  final speedStr = mbPerSec >= 0.1
                      ? '${mbPerSec.toStringAsFixed(1)} MB/s'
                      : '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
                  String etaStr = 'Downloading...';
                  if (bytesPerSec > 0) {
                    final remSec = ((combinedTotal - receivedCombined) / bytesPerSec).round().clamp(0, 3599);
                    etaStr = '${(remSec ~/ 60).toString().padLeft(2, '0')}:${(remSec % 60).toString().padLeft(2, '0')} remaining';
                  }
                  _nativeService.updateNotificationProgress(
                    title: realTitle,
                    progress: (prog * 100).toInt(),
                    speed: speedStr,
                    eta: etaStr,
                  );
                  _updateTask(
                    task.id,
                    (t) => t.copyWith(
                      progress: prog,
                      downloadedBytes: _formatBytes(receivedCombined),
                      totalBytes: totalFormatted,
                      speed: speedStr,
                      eta: etaStr,
                    ),
                  );
                }
              }

              try {
                await _downloadChunkedUrlToFile(
                  url: vUrl,
                  totalBytes: vTotal,
                  dest: vTemp,
                  headers: vHeaders,
                  job: job,
                  onDeltaBytes: onChunkProgress,
                );
                if (job.isCancelled) return;
                await _downloadChunkedUrlToFile(
                  url: aUrl,
                  totalBytes: aTotal,
                  dest: aTemp,
                  headers: vHeaders,
                  job: job,
                  onDeltaBytes: onChunkProgress,
                );
                if (job.isCancelled) return;

                _updateTask(
                  task.id,
                  (t) => t.copyWith(
                    progress: 0.94,
                    status: DownloadStatus.converting,
                    speed: 'Muxing...',
                    eta: 'Merging Video + Audio',
                  ),
                );

                final muxOk = await VideoEditorService.muxVideoAndAudio(
                  videoPath: vTemp.path,
                  audioPath: aTemp.path,
                  outputPath: outPath,
                );
                try { if (vTemp.existsSync()) vTemp.deleteSync(); } catch (_) {}
                try { if (aTemp.existsSync()) aTemp.deleteSync(); } catch (_) {}

                if (!muxOk || !File(outPath).existsSync()) {
                  throw Exception('Video + Audio muxing failed');
                }

                job.yt?.close();
                job.httpClient?.close();
                _activeJobs.remove(task.id);

                final finalSize = File(outPath).lengthSync();
                final finalSizeStr = _formatBytes(finalSize);
                if (!isCustom && Platform.isAndroid) {
                  try {
                    final platformDirName = settings.organizeByPlatform ? '/YouTube' : '';
                    final pubDir = Directory('/storage/emulated/0/Download/AllDown/$subFolder$platformDirName');
                    if (!pubDir.existsSync()) pubDir.createSync(recursive: true);
                    File(outPath).copySync('${pubDir.path}/$safeName.mp4');
                  } catch (_) {}
                }

                _updateTask(
                  task.id,
                  (t) => t.copyWith(
                    progress: 1.0,
                    status: DownloadStatus.completed,
                    downloadedBytes: finalSizeStr,
                    totalBytes: finalSizeStr,
                    sizeFormatted: finalSizeStr,
                    speed: '0.0 MB/s',
                    eta: 'Completed',
                  ),
                );

                _ref.read(mediaLibraryProvider.notifier).addItem(
                  MediaItem(
                    id: 'lib_${task.id}',
                    title: realTitle,
                    channel: realChannel,
                    duration: realDuration,
                    thumbnailUrl: realThumb,
                    localPath: outPath,
                    format: 'MP4',
                    resolution: resLabel,
                    sizeFormatted: finalSizeStr,
                    completedDateFormatted: 'Completed Just Now',
                    isAudio: false,
                    platform: 'YouTube',
                  ),
                );

                _retryCounts.remove(task.id);
                if (settings.notifyOnComplete) {
                  _nativeService.showCompletionNotification(title: realTitle);
                }
                _promoteNextQueued();
                if (activeCount == 0) _nativeService.stopForegroundService();
                return;
              } catch (e) {
                try { if (vTemp.existsSync()) vTemp.deleteSync(); } catch (_) {}
                try { if (aTemp.existsSync()) aTemp.deleteSync(); } catch (_) {}
                rethrow;
              }
            }

            final vClient = http.Client();
            final aClient = http.Client();
            job.httpClient = vClient;
            try {
              final vResp = await _sendConfiguredRequest(vClient, vUrl, settings, extraHeaders: vHeaders);
              final aResp = await _sendConfiguredRequest(aClient, aUrl, settings, extraHeaders: vHeaders);

              if (vResp.statusCode < 400 && aResp.statusCode < 400) {
                final vMime = (chosenVideo['mime'] as String).toLowerCase();
                final aMime = (chosenAudio['mime'] as String).toLowerCase();
                await _downloadDualStreamsAndMux(
                  job: job,
                  task: task,
                  videoStream: vResp.stream,
                  videoBytes: vResp.contentLength ?? vTotal,
                  videoExt: vMime.contains('webm') ? 'webm' : 'mp4',
                  audioStream: aResp.stream,
                  audioBytes: aResp.contentLength ?? aTotal,
                  audioExt: aMime.contains('webm') ? 'webm' : 'm4a',
                  targetDir: targetDir,
                  isCustom: isCustom,
                  subFolder: subFolder,
                  settings: settings,
                  realTitle: realTitle,
                  realChannel: realChannel,
                  realThumb: realThumb,
                  realDuration: realDuration,
                  actualResolution: chosenVideo['quality'] as String? ?? '${chosenVideo['height']}p',
                  realPlatform: 'YouTube',
                );
                return;
              }
            } finally {
              aClient.close();
            }
          }
        }

        final manifest = await _fetchYoutubeManifestWithFallback(yt, ytId);

        StreamInfo streamInfo;
        final hasRateBypassAudio = manifest.audioOnly.any((s) => s.url.queryParameters['ratebypass'] == 'yes');

        if (task.isAudio && hasRateBypassAudio) {
          final audioList = manifest.audioOnly.toList()
            ..sort((a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond));
          final preferWebm = settings.audioCodec == AudioCodec.opus;
          final codecFiltered = audioList.where((s) =>
              preferWebm ? s.container.name.toLowerCase().contains('webm') : !s.container.name.toLowerCase().contains('webm')).toList();
          final candidates = codecFiltered.isNotEmpty ? codecFiltered : audioList;
          final requestedAudioRes = task.resolution.toLowerCase();
          if (requestedAudioRes.contains('128') || (!requestedAudioRes.contains('kbps') && settings.audioBitrate.startsWith('128'))) {
            streamInfo = candidates.first;
          } else if ((requestedAudioRes.contains('192') || (!requestedAudioRes.contains('kbps') && settings.audioBitrate.startsWith('192'))) &&
              candidates.length > 1) {
            streamInfo = candidates[candidates.length ~/ 2];
          } else if ((requestedAudioRes.contains('256') || (!requestedAudioRes.contains('kbps') && settings.audioBitrate.startsWith('256'))) &&
              candidates.length > 2) {
            streamInfo = candidates[candidates.length - 2];
          } else {
            streamInfo = candidates.last;
          }
          actualResolution = '${(streamInfo.bitrate.kiloBitsPerSecond).toStringAsFixed(0)} kbps';
          actualFormat = settings.audioCodec == AudioCodec.opus
              ? 'OPUS'
              : 'M4A';
          ext = actualFormat.toLowerCase();
        } else if (task.isAudio && manifest.muxed.isNotEmpty) {
          // When YouTube throttles or caps adaptive audio streams with 1MB 403,
          // fallback to itag 18 (muxed stream) which has ratebypass=yes and downloads full high-quality audio at 18+ MB/s!
          final m18 = manifest.muxed.where((s) => s.tag == 18).toList();
          streamInfo = m18.isNotEmpty ? m18.first : manifest.muxed.first;
          actualResolution = 'Audio 320 kbps (M4A)';
          actualFormat = 'M4A';
          ext = 'm4a';
        } else if (task.isAudio && manifest.audioOnly.isNotEmpty) {
          streamInfo = manifest.audioOnly.withHighestBitrate();
          actualResolution = '${(streamInfo.bitrate.kiloBitsPerSecond).toStringAsFixed(0)} kbps';
          actualFormat = settings.audioCodec == AudioCodec.opus ? 'OPUS' : 'M4A';
          ext = actualFormat.toLowerCase();
        } else {
          // Check if user requested 4K or 1080p and adaptive videoOnly + audioOnly streams exist for muxing
          final targetRes = task.resolution.toLowerCase();
          final cap480 = settings.maxResolution == MaxResolution.res480p;
          final cap720 = settings.maxResolution == MaxResolution.res720p;
          final wantsHighRes = !cap480 && !cap720 && (targetRes.contains('4k') || targetRes.contains('2160') || targetRes.contains('1080'));

          if (wantsHighRes && manifest.videoOnly.isNotEmpty && manifest.audioOnly.isNotEmpty) {
            final maxHeight = (targetRes.contains('4k') || targetRes.contains('2160')) ? 2160 : 1080;
            final eligibleVideo = manifest.videoOnly
                .where((v) => v.videoResolution.height <= maxHeight)
                .toList()
              ..sort((a, b) {
                final hCmp = a.videoResolution.height.compareTo(b.videoResolution.height);
                if (hCmp != 0) return hCmp;
                // Prefer MP4 container for instant lossless MediaMuxer fast-path
                final aMp4 = a.container.name.toLowerCase() == 'mp4' ? 1 : 0;
                final bMp4 = b.container.name.toLowerCase() == 'mp4' ? 1 : 0;
                if (aMp4 != bMp4) return aMp4.compareTo(bMp4);
                return a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond);
              });

            if (eligibleVideo.isNotEmpty && eligibleVideo.last.videoResolution.height > 720) {
              final chosenVideo = eligibleVideo.last;
              final mp4Audio = manifest.audioOnly
                  .where((a) => a.container.name.toLowerCase() == 'mp4')
                  .toList()
                ..sort((a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond));
              final chosenAudio = mp4Audio.isNotEmpty
                  ? mp4Audio.last
                  : manifest.audioOnly.withHighestBitrate();

              actualResolution = chosenVideo.qualityLabel;
              actualFormat = 'MP4';

              try {
                await _downloadDualStreamsAndMux(
                  job: job,
                  task: task,
                  videoStream: yt.videos.streamsClient.get(chosenVideo),
                  videoBytes: chosenVideo.size.totalBytes,
                  videoExt: chosenVideo.container.name.toLowerCase(),
                  audioStream: yt.videos.streamsClient.get(chosenAudio),
                  audioBytes: chosenAudio.size.totalBytes,
                  audioExt: chosenAudio.container.name.toLowerCase(),
                  targetDir: targetDir,
                  isCustom: isCustom,
                  subFolder: subFolder,
                  settings: settings,
                  realTitle: realTitle,
                  realChannel: realChannel,
                  realThumb: realThumb,
                  realDuration: realDuration,
                  actualResolution: actualResolution,
                  realPlatform: 'YouTube',
                );
                return;
              } catch (dualErr) {
                if (job.isCancelled || manifest.muxed.isEmpty) rethrow;
                // Fallback to muxed stream if adaptive stream returned 403 or mux failed
              }
            }
          }

          if (manifest.muxed.isNotEmpty) {
            // Select muxed stream matching user's chosen resolution & global maxResolution cap
            final muxedList = manifest.muxed.toList()
              ..sort((a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond));
            if (targetRes.contains('480') || cap480) {
              final m480 = muxedList.where((s) => s.qualityLabel.contains('480') || s.qualityLabel.contains('360')).toList();
              streamInfo = m480.isNotEmpty ? m480.last : muxedList.first;
            } else if (targetRes.contains('720') || cap720) {
              final m720 = muxedList.where((s) => s.qualityLabel.contains('720') || s.qualityLabel.contains('480')).toList();
              streamInfo = m720.isNotEmpty ? m720.last : muxedList.last;
            } else {
              streamInfo = muxedList.last;
            }
            actualResolution = '${task.resolution} (${streamInfo.qualityLabel})';
            actualFormat = settings.autoRemuxToMp4 ? 'MP4' : settings.videoContainer.toUpperCase();
            ext = actualFormat.toLowerCase();
          } else if (manifest.videoOnly.isNotEmpty) {
            streamInfo = manifest.videoOnly.withHighestBitrate();
            actualResolution = streamInfo.qualityLabel;
            actualFormat = settings.autoRemuxToMp4 ? 'MP4' : settings.videoContainer.toUpperCase();
            ext = actualFormat.toLowerCase();
          } else {
            throw Exception('No downloadable streams found for this YouTube video.');
          }
        }

        totalBytes = streamInfo.size.totalBytes;
        byteStream = yt.videos.streamsClient.get(streamInfo);
      } else if (twitterId != null) {
        // X (Twitter) real MP4 video extractor
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting X video stream...",
            eta: "Resolving MP4...",
            progress: 0.03,
          ),
        );

        final resolved = await MetadataFetcherService.resolveTwitterStream(
          twitterId,
          preferredResolution: task.resolution,
        );
        if (resolved == null) {
          throw Exception('Could not extract MP4 video from this X post.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'X (Twitter)';

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(client, resolved.streamUrl, settings);
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        totalBytes = resp.contentLength ?? 0;
        byteStream = resp.stream;
      } else if (isTikTok) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting TikTok video...",
            eta: "Resolving MP4...",
            progress: 0.03,
          ),
        );

        final resolved = await MetadataFetcherService.resolveTikTokStream(task.url);
        if (resolved == null) {
          throw Exception('Could not extract TikTok MP4 stream.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'TikTok';

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(client, resolved.streamUrl, settings);
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        totalBytes = resp.contentLength ?? 0;
        byteStream = resp.stream;
      } else if (isFacebook) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting Facebook video...",
            eta: "Resolving MP4...",
            progress: 0.03,
          ),
        );

        final resolved = await MetadataFetcherService.resolveFacebookStream(
          task.url,
          preferredResolution: task.resolution,
        );
        if (resolved == null) {
          throw Exception('Could not extract direct MP4 from this Facebook video.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'Facebook';

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(client, resolved.streamUrl, settings);
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        totalBytes = resp.contentLength ?? 0;
        byteStream = resp.stream;
      } else if (isInstagram) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting Instagram video...",
            eta: "Resolving MP4...",
            progress: 0.03,
          ),
        );

        var resolved = await MetadataFetcherService.resolveInstagramStream(
          task.url,
          preferredResolution: task.resolution,
          cookiesHeader: settings.cookiesActive ? settings.cookiesHeader : null,
        );

        // Native WebView fallback if direct fetch got blocked or gated
        if (resolved == null) {
          try {
            _updateTask(
              task.id,
              (t) => t.copyWith(
                speed: "Connecting via WebView...",
                eta: "Bypassing gating...",
                progress: 0.05,
              ),
            );
            final webViewRes = await _nativeService.webViewFetch(url: task.url);
            final webViewHtml = webViewRes?['body'] as String?;
            if (webViewHtml != null && webViewHtml.isNotEmpty) {
              final fbcdnRegex = RegExp(r'''https?:\\?\/\\?\/[^\s"'<>]*(?:fbcdn\.net|cdninstagram\.com)[^\s"'<>]+\.mp4[^\s"'<>]*''');
              final m = fbcdnRegex.firstMatch(webViewHtml);
              if (m != null) {
                var c = m.group(0)!.replaceAll(r'\/', '/').replaceAll(r'\u0026', '&').replaceAll('&amp;', '&');
                resolved = ResolvedDirectStream(
                  streamUrl: c,
                  title: 'Instagram Video',
                  author: 'Instagram Creator',
                  duration: '00:30',
                  thumbnailUrl: '',
                  resolutionLabel: 'HD MP4',
                  platform: 'Instagram',
                );
              }
            }
          } catch (_) {}
        }

        if (resolved == null) {
          throw Exception('INSTAGRAM_LOGIN_REQUIRED: Nije moguće dohvatiti Instagram video. Ako je sadržaj privatan, uvezite kolačiće u Postavkama.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'Instagram';

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(
          client,
          resolved.streamUrl,
          settings,
          extraHeaders: {
            'Referer': 'https://www.instagram.com/',
          },
        );
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        totalBytes = resp.contentLength ?? 0;
        byteStream = resp.stream;
      } else if (isStreamable) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Extracting Streamable video...",
            eta: "Resolving MP4...",
            progress: 0.03,
          ),
        );

        final resolved = await MetadataFetcherService.resolveStreamableStream(task.url);
        if (resolved == null) {
          throw Exception('Could not extract Streamable MP4 stream.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'Streamable';

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(client, resolved.streamUrl, settings);
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        totalBytes = resp.contentLength ?? 0;
        byteStream = resp.stream;
      } else if (RemoteRulesService.isVimeoUrl(task.url)) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Connecting to Vimeo...",
            eta: "Checking stream permissions...",
            progress: 0.04,
          ),
        );

        final vimeoId = RemoteRulesService.extractVimeoId(task.url);
        if (vimeoId == null) {
          throw Exception('Invalid Vimeo video link.');
        }

        final configRes = await _nativeService.nativeHttpGet(
          url: 'https://player.vimeo.com/video/$vimeoId/config',
          headers: {
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
            'Referer': 'https://vimeo.com/',
          },
        );

        if (configRes == null || configRes['statusCode'] != 200) {
          throw Exception('Could not fetch Vimeo configuration.');
        }

        final configJson = jsonDecode(configRes['body'] as String) as Map<String, dynamic>;
        final videoInfo = configJson['video'] as Map<String, dynamic>?;
        if (videoInfo != null) {
          final t = (videoInfo['title'] as String? ?? '').trim();
          if (t.isNotEmpty) realTitle = t;
          final thumbs = videoInfo['thumbs'] as Map<String, dynamic>?;
          if (thumbs != null && thumbs.isNotEmpty) {
            realThumb = thumbs.values.last.toString();
          }
          final dur = videoInfo['duration'];
          if (dur is num) {
            realDuration = MetadataFetcherService.formatDuration(Duration(seconds: dur.toInt()));
          }
        }

        final files = configJson['request']?['files'] as Map<String, dynamic>?;
        final progressive = (files?['progressive'] as List?) ?? [];

        if (progressive.isNotEmpty) {
          final progressiveList = progressive.whereType<Map<String, dynamic>>().toList();
          progressiveList.sort((a, b) => ((b['height'] as num?)?.toInt() ?? 0).compareTo((a['height'] as num?)?.toInt() ?? 0));
          final chosen = progressiveList.first;
          final directMp4Url = chosen['url'] as String;
          actualResolution = '${chosen['height']}p';
          realPlatform = 'Vimeo';

          final client = http.Client();
          job.httpClient = client;
          final resp = await _sendConfiguredRequest(client, directMp4Url, settings);
          if (resp.statusCode >= 400) {
            throw Exception('HTTP ${resp.statusCode}');
          }
          totalBytes = resp.contentLength ?? 0;
          byteStream = resp.stream;
        } else {
          throw Exception('DRM_VIMEO: Ovaj Vimeo video je zaštićen autorskim DRM pravima i autor nije omogućio preuzimanje.');
        }
      } else if (RemoteRulesService.isDailymotionUrl(task.url)) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Connecting to Dailymotion...",
            eta: "Resolving metadata...",
            progress: 0.03,
          ),
        );

        final dlr = await RemoteRulesService.resolveViaDlr(task.url);
        if (dlr != null && dlr.success) {
          realTitle = dlr.title;
          realChannel = dlr.author;
          realDuration = dlr.durationFormatted;
          if (dlr.thumbnailUrl.isNotEmpty) {
            realThumb = dlr.thumbnailUrl;
          }
          actualResolution = dlr.bestResolution;
          realPlatform = dlr.platform;
        }

        await _downloadHlsSegments(
          job: job,
          task: task,
          dlr: dlr,
          targetDir: targetDir,
          isCustom: isCustom,
          subFolder: subFolder,
          settings: settings,
          realTitle: realTitle,
          realChannel: realChannel,
          realThumb: realThumb,
          realDuration: realDuration,
          actualResolution: actualResolution,
          realPlatform: realPlatform,
        );
        return;
      } else if (MetadataFetcherService.isRedditUrl(task.url) || RemoteRulesService.isRedditUrl(task.url)) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Connecting to Reddit...",
            eta: "Resolving video stream...",
            progress: 0.03,
          ),
        );

        // Try Worker DLR first (supports native Reddit JSON + separate DASH audio for muxing)
        final dlr = await RemoteRulesService.resolveViaDlr(task.url);
        if (dlr != null && dlr.success && dlr.bestStreamUrl.isNotEmpty) {
          realTitle = dlr.title;
          realChannel = dlr.author;
          realDuration = dlr.durationFormatted;
          if (dlr.thumbnailUrl.isNotEmpty) realThumb = dlr.thumbnailUrl;
          actualResolution = dlr.bestResolution;
          realPlatform = 'Reddit';
          actualFormat = 'MP4';

          if (dlr.bestAudioUrl != null && dlr.bestAudioUrl!.isNotEmpty) {
            final vClient = http.Client();
            final aClient = http.Client();
            job.httpClient = vClient;
            try {
              final vResp = await _sendConfiguredRequest(vClient, dlr.bestStreamUrl, settings, extraHeaders: dlr.headers);
              final aResp = await _sendConfiguredRequest(aClient, dlr.bestAudioUrl!, settings, extraHeaders: dlr.headers);
              if (vResp.statusCode < 400 && aResp.statusCode < 400) {
                await _downloadDualStreamsAndMux(
                  job: job,
                  task: task,
                  videoStream: vResp.stream,
                  videoBytes: vResp.contentLength ?? 0,
                  videoExt: 'mp4',
                  audioStream: aResp.stream,
                  audioBytes: aResp.contentLength ?? 0,
                  audioExt: 'mp4',
                  targetDir: targetDir,
                  isCustom: isCustom,
                  subFolder: subFolder,
                  settings: settings,
                  realTitle: realTitle,
                  realChannel: realChannel,
                  realThumb: realThumb,
                  realDuration: realDuration,
                  actualResolution: actualResolution,
                  realPlatform: 'Reddit',
                );
                return;
              }
            } finally {
              aClient.close();
            }
          }
        }

        final resolved = await MetadataFetcherService.resolveRedditStream(
          task.url,
          preferredResolution: task.resolution,
        );

        if (resolved == null) {
          throw Exception('Could not extract direct stream from this Reddit post.');
        }

        realTitle = resolved.title;
        realChannel = resolved.author;
        realDuration = resolved.duration;
        if (resolved.thumbnailUrl.isNotEmpty) {
          realThumb = resolved.thumbnailUrl;
        }
        actualResolution = resolved.resolutionLabel;
        realPlatform = 'Reddit';

        if (resolved.isHls) {
          await _downloadHlsSegments(
            job: job,
            task: task,
            dlr: null,
            directM3u8Url: resolved.streamUrl,
            targetDir: targetDir,
            isCustom: isCustom,
            subFolder: subFolder,
            settings: settings,
            realTitle: realTitle,
            realChannel: realChannel,
            realThumb: realThumb,
            realDuration: realDuration,
            actualResolution: actualResolution,
            realPlatform: realPlatform,
          );
          return;
        } else {
          final client = http.Client();
          job.httpClient = client;
          final resp = await _sendConfiguredRequest(
            client,
            resolved.streamUrl,
            settings,
            rangeStartBytes: existingPartBytes,
            extraHeaders: {
              'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
              'Referer': 'https://rapidsave.com/',
            },
          );
          if (resp.statusCode >= 400) {
            throw Exception('HTTP ${resp.statusCode}');
          }
          if (resp.statusCode == 206 && existingPartBytes > 0) {
            appendMode = true;
            resumeOffsetBytes = existingPartBytes;
            totalBytes = existingPartBytes + (resp.contentLength ?? 0);
          } else {
            totalBytes = resp.contentLength ?? 0;
          }
          byteStream = resp.stream;
        }
      } else if (RemoteRulesService.isSoundCloudUrl(task.url)) {
        _updateTask(
          task.id,
          (t) => t.copyWith(
            speed: "Connecting to SoundCloud...",
            eta: "Resolving audio stream...",
            progress: 0.03,
          ),
        );

        final dlr = await RemoteRulesService.resolveViaDlr(task.url);
        if (dlr == null || !dlr.success || dlr.bestStreamUrl.isEmpty) {
          throw Exception('Could not extract audio stream from SoundCloud.');
        }

        realTitle = dlr.title;
        realChannel = dlr.author;
        realDuration = dlr.durationFormatted;
        if (dlr.thumbnailUrl.isNotEmpty) {
          realThumb = dlr.thumbnailUrl;
        }
        actualResolution = dlr.bestResolution;
        realPlatform = 'SoundCloud';
        actualFormat = dlr.isHls ? 'M4A' : 'MP3';
        ext = actualFormat.toLowerCase();

        if (dlr.isHls) {
          await _downloadHlsSegments(
            job: job,
            task: task,
            dlr: dlr,
            directM3u8Url: dlr.bestStreamUrl,
            targetDir: targetDir,
            isCustom: isCustom,
            subFolder: subFolder,
            settings: settings,
            realTitle: realTitle,
            realChannel: realChannel,
            realThumb: realThumb,
            realDuration: realDuration,
            actualResolution: actualResolution,
            realPlatform: realPlatform,
          );
          return;
        } else {
          final client = http.Client();
          job.httpClient = client;
          final resp = await _sendConfiguredRequest(
            client,
            dlr.bestStreamUrl,
            settings,
            rangeStartBytes: existingPartBytes,
            extraHeaders: dlr.headers,
          );
          if (resp.statusCode >= 400) {
            throw Exception('HTTP ${resp.statusCode}');
          }
          if (resp.statusCode == 206 && existingPartBytes > 0) {
            appendMode = true;
            resumeOffsetBytes = existingPartBytes;
            totalBytes = existingPartBytes + (resp.contentLength ?? 0);
          } else {
            totalBytes = resp.contentLength ?? 0;
          }
          byteStream = resp.stream;
        }
      } else {
        // Direct media URL or generic webpage containing video/audio
        ResolvedDirectStream? resolvedStream;
        if (!isDirectMedia) {
          _updateTask(
            task.id,
            (t) => t.copyWith(
              speed: "Scanning webpage for media streams...",
              eta: "Resolving...",
              progress: 0.03,
            ),
          );
          resolvedStream = await MetadataFetcherService.resolveGenericWebpageStream(task.url);
        }

        final targetDownloadUrl = resolvedStream != null ? resolvedStream.streamUrl : task.url;
        if (resolvedStream != null) {
          realTitle = resolvedStream.title;
          realChannel = resolvedStream.author;
          if (resolvedStream.thumbnailUrl.isNotEmpty) {
            realThumb = resolvedStream.thumbnailUrl;
          }
          realPlatform = resolvedStream.platform;
          actualResolution = resolvedStream.resolutionLabel;
        }

        final client = http.Client();
        job.httpClient = client;
        final resp = await _sendConfiguredRequest(
          client,
          targetDownloadUrl,
          settings,
          rangeStartBytes: existingPartBytes,
        );
        if (resp.statusCode >= 400) {
          throw Exception('HTTP ${resp.statusCode}');
        }
        final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
        if (contentType.contains('text/html')) {
          throw Exception('URL points to a webpage with no downloadable media stream.');
        }

        if (contentType.contains('webm')) {
          ext = 'webm';
          actualFormat = 'WEBM';
        } else if (contentType.contains('audio/mpeg') || contentType.contains('audio/mp3')) {
          ext = 'mp3';
          actualFormat = 'MP3';
        } else if (contentType.contains('audio/mp4') || contentType.contains('audio/m4a') || contentType.contains('audio/aac')) {
          ext = 'm4a';
          actualFormat = 'M4A';
        } else if (contentType.contains('video/mp4')) {
          ext = 'mp4';
          actualFormat = 'MP4';
        }

        if (resp.statusCode == 206 && existingPartBytes > 0) {
          appendMode = true;
          resumeOffsetBytes = existingPartBytes;
          totalBytes = existingPartBytes + (resp.contentLength ?? 0);
        } else {
          totalBytes = resp.contentLength ?? 0;
        }
        byteStream = resp.stream;
        realChannel = Uri.tryParse(targetDownloadUrl)?.host.replaceFirst('www.', '') ?? realChannel;
      }

      final safeName = _sanitizeFileName(realTitle);
      final savePath = '${targetDir.path}/${safeName}_${DateTime.now().millisecondsSinceEpoch}.$ext';
      job.filePath = partPath;
      final sink = partFile.openWrite(mode: appendMode ? FileMode.append : FileMode.write);
      job.fileSink = sink;

      final totalFormatted = totalBytes > 0 ? _formatBytes(totalBytes) : task.totalBytes;

      _updateTask(
        task.id,
        (t) => t.copyWith(
          title: realTitle,
          thumbnailUrl: realThumb,
          duration: realDuration,
          resolution: actualResolution,
          format: actualFormat,
          platform: realPlatform,
          sizeFormatted: totalFormatted,
          totalBytes: totalFormatted,
          status: DownloadStatus.active,
        ),
      );

      int receivedBytes = resumeOffsetBytes;
      int sessionReceivedBytes = 0;
      final stopwatch = Stopwatch()..start();
      int lastUpdateMs = 0;

      job.subscription = byteStream.listen(
        (chunk) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          sessionReceivedBytes += chunk.length;

          final nowMs = stopwatch.elapsedMilliseconds;
          if (nowMs - lastUpdateMs >= 350 || (totalBytes > 0 && receivedBytes >= totalBytes)) {
            lastUpdateMs = nowMs;
            final prog = totalBytes > 0
                ? (receivedBytes / totalBytes).clamp(0.01, 0.99)
                : 0.5;
            final elapsedSec = (nowMs / 1000.0).clamp(0.1, 86400.0);
            final bytesPerSec = sessionReceivedBytes / elapsedSec;
            final mbPerSec = bytesPerSec / (1024 * 1024);
            final speedStr = mbPerSec >= 0.1
                ? '${mbPerSec.toStringAsFixed(1)} MB/s'
                : '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';

            String etaStr = 'Downloading...';
            if (totalBytes > 0 && bytesPerSec > 0) {
              final remSec = ((totalBytes - receivedBytes) / bytesPerSec).round().clamp(0, 3599);
              final m = (remSec ~/ 60).toString().padLeft(2, '0');
              final s = (remSec % 60).toString().padLeft(2, '0');
              etaStr = '$m:$s remaining';
            }

            _nativeService.updateNotificationProgress(
              title: realTitle,
              progress: (prog * 100).toInt(),
              speed: speedStr,
              eta: etaStr,
            );

            _updateTask(
              task.id,
              (t) => t.copyWith(
                progress: prog,
                downloadedBytes: _formatBytes(receivedBytes),
                totalBytes: totalFormatted,
                speed: speedStr,
                eta: etaStr,
              ),
            );
          }
        },
        onDone: () async {
          await sink.flush();
          await sink.close();
          job.yt?.close();
          job.httpClient?.close();
          _activeJobs.remove(task.id);

          final file = File(savePath);
          if (partFile.existsSync()) {
            try {
              partFile.renameSync(savePath);
            } catch (_) {
              partFile.copySync(savePath);
              try { partFile.deleteSync(); } catch (_) {}
            }
          }

          final finalSize = file.existsSync() ? file.lengthSync() : receivedBytes;
          final finalSizeStr = _formatBytes(finalSize);

          String finalPath = savePath;
          if (!isCustom) {
            try {
              final platformDirName = settings.organizeByPlatform
                  ? '/${_sanitizeFileName(realPlatform.replaceAll(' (Twitter)', ''))}'
                  : '';
              final pubDir = Directory('/storage/emulated/0/Download/AllDown/$subFolder$platformDirName');
              if (!pubDir.existsSync()) {
                pubDir.createSync(recursive: true);
              }
              final pubFile = File('${pubDir.path}/$safeName.$ext');
              file.copySync(pubFile.path);
            } catch (_) {}
          }

          _updateTask(
            task.id,
            (t) => t.copyWith(
              progress: 1.0,
              status: DownloadStatus.completed,
              downloadedBytes: finalSizeStr,
              totalBytes: finalSizeStr,
              sizeFormatted: finalSizeStr,
              speed: "0.0 MB/s",
              eta: "Completed",
            ),
          );

          _ref.read(mediaLibraryProvider.notifier).addItem(
            MediaItem(
              id: "lib_${task.id}",
              title: realTitle,
              channel: realChannel,
              duration: realDuration,
              thumbnailUrl: realThumb,
              localPath: finalPath,
              format: actualFormat,
              resolution: actualResolution,
              sizeFormatted: finalSizeStr,
              completedDateFormatted: "Completed Just Now",
              isAudio: task.isAudio,
              platform: realPlatform,
            ),
          );

          _retryCounts.remove(task.id);

          if (settings.notifyOnComplete) {
            _nativeService.showCompletionNotification(title: realTitle);
          }

          _promoteNextQueued();
          if (activeCount == 0) {
            _nativeService.stopForegroundService();
          }
        },
        onError: (e) async {
          await job.cancelAndClean(deleteFile: true);
          _activeJobs.remove(task.id);
          await _handleFailureOrRetry(task, settings, "Download Error - Tap Resume");
        },
        cancelOnError: true,
      );
    } catch (e, stack) {
      await job.cancelAndClean(deleteFile: true);
      _activeJobs.remove(task.id);
      final errorMsg = e.toString();
      // ignore: avoid_print
      print('ALLDOWN_TASK_ERROR: $errorMsg\n$stack');
      if (errorMsg.contains('DRM_VIMEO') || errorMsg.contains('DRM_PROTECTED')) {
        _retryCounts.remove(task.id);
        _updateTask(
          task.id,
          (t) => t.copyWith(
            status: DownloadStatus.paused,
            speed: "0.0 MB/s",
            eta: "DRM zaštićeno (autor ne dopušta preuzimanje)",
          ),
        );
        return;
      }
      if (errorMsg.contains('INSTAGRAM_LOGIN_REQUIRED')) {
        _retryCounts.remove(task.id);
        _updateTask(
          task.id,
          (t) => t.copyWith(
            status: DownloadStatus.paused,
            speed: "0.0 MB/s",
            eta: "Instagram: prijava potrebna (uvezite cookies u postavkama)",
          ),
        );
        return;
      }
      final cleanMsg = errorMsg.replaceAll('Exception: ', '').trim();
      await _handleFailureOrRetry(task, settings, cleanMsg.isNotEmpty ? cleanMsg : "Stream error");
    }
  }

  Future<void> _handleFailureOrRetry(
    DownloadTask task,
    AppSettings settings,
    String fallbackMessage,
  ) async {
    final currentRetries = _retryCounts[task.id] ?? 0;
    if (settings.autoRetry && currentRetries < 2) {
      final nextRetry = currentRetries + 1;
      _retryCounts[task.id] = nextRetry;
      _updateTask(
        task.id,
        (t) => t.copyWith(
          status: DownloadStatus.active,
          speed: "Auto-Retrying...",
          eta: "Retry attempt $nextRetry/2...",
        ),
      );
      await Future.delayed(const Duration(seconds: 2));
      if (mounted) {
        _startRealDownload(task);
      }
      return;
    }

    _retryCounts.remove(task.id);
    _updateTask(
      task.id,
      (t) => t.copyWith(
        status: DownloadStatus.paused,
        speed: "0.0 MB/s",
        eta: fallbackMessage,
      ),
    );
    _promoteNextQueued();
    if (activeCount == 0) {
      _nativeService.stopForegroundService();
    }
  }

  void _updateTask(String id, DownloadTask Function(DownloadTask) updater) {
    if (!mounted) return;
    state = state.map((t) => t.id == id ? updater(t) : t).toList();
    _storage.saveQueue(state);
  }

  void _promoteNextQueued() {
    final maxConcurrent = _ref.read(settingsProvider).maxConcurrentDownloads;
    while (activeCount < maxConcurrent) {
      final queuedIndex = state.indexWhere((t) => t.status == DownloadStatus.queued);
      if (queuedIndex == -1) break;
      final promoted = state[queuedIndex];
      startTaskNow(promoted.id);
    }
  }

  void pauseTask(String id) {
    final job = _activeJobs[id];
    job?.subscription?.pause();
    _updateTask(
      id,
      (t) => t.copyWith(status: DownloadStatus.paused, speed: "0.0 MB/s", eta: "Paused"),
    );
    if (activeCount == 0) {
      _nativeService.stopForegroundService();
    }
  }

  void resumeTask(String id) {
    final job = _activeJobs[id];
    if (job != null && job.subscription != null) {
      job.subscription!.resume();
      _updateTask(
        id,
        (t) => t.copyWith(status: DownloadStatus.active, eta: "Resuming..."),
      );
    } else {
      final taskIndex = state.indexWhere((t) => t.id == id);
      if (taskIndex != -1) {
        final task = state[taskIndex].copyWith(status: DownloadStatus.active, eta: "Reconnecting...");
        _updateTask(id, (_) => task);
        _startRealDownload(task);
      }
    }
  }

  void cancelTask(String id) async {
    final job = _activeJobs.remove(id);
    await job?.cancelAndClean(deleteFile: true);
    state = state.where((t) => t.id != id).toList();
    _storage.saveQueue(state);
    if (activeCount == 0) {
      _nativeService.stopForegroundService();
    }
  }

  void startTaskNow(String id) {
    final idx = state.indexWhere((t) => t.id == id);
    if (idx != -1) {
      final task = state[idx].copyWith(
        status: DownloadStatus.active,
        speed: "Connecting...",
        eta: "Starting...",
      );
      _updateTask(id, (_) => task);
      _startRealDownload(task);
    }
  }

  void boostPriority(String id) {
    _updateTask(id, (t) => t.copyWith(priority: 1));
    autoOrderQueue();
  }

  void autoOrderQueue() {
    int statusWeight(DownloadStatus s) {
      switch (s) {
        case DownloadStatus.active:
        case DownloadStatus.converting:
          return 0;
        case DownloadStatus.queued:
          return 1;
        case DownloadStatus.paused:
        case DownloadStatus.failed:
          return 2;
        case DownloadStatus.completed:
          return 3;
      }
    }

    final sorted = [...state]..sort((a, b) {
      final wCmp = statusWeight(a.status).compareTo(statusWeight(b.status));
      if (wCmp != 0) return wCmp;
      return b.priority.compareTo(a.priority);
    });
    state = sorted;
    _storage.saveQueue(state);
  }

  Future<void> _downloadHlsSegments({
    required _ActiveDownloadJob job,
    required DownloadTask task,
    required DlrResolvedMedia? dlr,
    String? directM3u8Url,
    required Directory targetDir,
    required bool isCustom,
    required String subFolder,
    required AppSettings settings,
    required String realTitle,
    required String realChannel,
    required String realThumb,
    required String realDuration,
    required String actualResolution,
    required String realPlatform,
  }) async {
    final client = http.Client();
    job.httpClient = client;

    try {
      String masterM3u8Url = directM3u8Url ?? (dlr?.bestStreamUrl ?? '');

      // Direct metadata fetch from device IP for Dailymotion (fixes IP-bound token 403 E030)
      if (RemoteRulesService.isDailymotionUrl(task.url) || (dlr != null && dlr.platform.toLowerCase().contains('daily'))) {
        final dailyId = RemoteRulesService.extractDailymotionId(task.url);
        if (dailyId != null) {
          _updateTask(
            task.id,
            (t) => t.copyWith(speed: "Dailymotion Token...", eta: "Generating device token..."),
          );
          final metaRes = await _nativeService.nativeHttpGet(
            url: 'https://www.dailymotion.com/player/metadata/video/$dailyId?app=com.dailymotion.neon',
            headers: {
              'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
              'Accept': 'application/json',
            },
          );
          if (metaRes != null && metaRes['statusCode'] == 200) {
            try {
              final root = jsonDecode(metaRes['body'] as String) as Map<String, dynamic>;
              final autoList = root['qualities']?['auto'] as List?;
              if (autoList != null && autoList.isNotEmpty) {
                final directUrl = autoList[0]['url'] as String?;
                if (directUrl != null && directUrl.isNotEmpty) {
                  masterM3u8Url = directUrl;
                }
              }
              final t = root['title'] as String?;
              if (t != null && t.isNotEmpty) realTitle = t;
              final owner = root['owner'] as Map<String, dynamic>?;
              if (owner != null) {
                realChannel = owner['screenname'] as String? ?? owner['username'] as String? ?? realChannel;
              }
              final posters = root['posters'] as Map<String, dynamic>?;
              if (posters != null && posters.isNotEmpty) {
                realThumb = posters.values.last.toString();
              }
              final dur = root['duration'];
              if (dur is num) {
                realDuration = MetadataFetcherService.formatDuration(Duration(seconds: dur.toInt()));
              }
            } catch (_) {}
          }
        }
      }

      if (masterM3u8Url.isEmpty) {
        throw Exception('No playable HLS stream found.');
      }

      // 1. Fetch master M3U8 (try webViewFetch first to bypass Cloudflare bot check, fallback to nativeHttpGet)
      String masterBody = '';
      Map<String, dynamic>? masterRes;
      try {
        masterRes = await _nativeService.webViewFetch(url: masterM3u8Url);
      } catch (_) {}
      if (masterRes == null || (masterRes['statusCode'] as int? ?? 0) < 200 || (masterRes['statusCode'] as int? ?? 0) >= 300) {
        masterRes = await _nativeService.nativeHttpGet(
          url: masterM3u8Url,
          headers: {
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
            'Sec-Fetch-Mode': 'cors',
            'Accept': '*/*',
          },
        );
      }

      final masterCode = masterRes?['statusCode'] as int? ?? 0;
      if (masterCode >= 200 && masterCode < 300) {
        masterBody = masterRes!['body'] as String? ?? '';
      } else {
        throw Exception('HLS Master Manifest HTTP $masterCode');
      }

      if (masterBody.contains('METHOD=SAMPLE-AES') || masterBody.contains('skd://drm') || masterM3u8Url.contains('/playlist/drm/')) {
        throw Exception('DRM_PROTECTED: Ovaj video je zaštićen DRM enkripcijom.');
      }

      String mediaPlaylistUrl = masterM3u8Url;
      final masterLines = masterBody.split('\n').map((l) => l.trim()).toList();
      if (masterLines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
        final variants = <Map<String, dynamic>>[];
        for (int i = 0; i < masterLines.length; i++) {
          if (masterLines[i].startsWith('#EXT-X-STREAM-INF') && i + 1 < masterLines.length) {
            final inf = masterLines[i];
            final nextLine = masterLines[i + 1];
            if (nextLine.isNotEmpty && !nextLine.startsWith('#')) {
              final bwMatch = RegExp(r'BANDWIDTH=(\d+)').firstMatch(inf);
              final bw = bwMatch != null ? int.tryParse(bwMatch.group(1)!) ?? 0 : 0;
              variants.add({'bw': bw, 'url': nextLine});
            }
          }
        }
        if (variants.isNotEmpty) {
          variants.sort((a, b) => (b['bw'] as int).compareTo(a['bw'] as int));
          mediaPlaylistUrl = Uri.parse(masterM3u8Url).resolve(variants.first['url'] as String).toString();
        }
      }

      // 2. Fetch media segments playlist (try webViewFetch first, fallback to nativeHttpGet)
      String mediaBody = '';
      Map<String, dynamic>? subRes;
      try {
        subRes = await _nativeService.webViewFetch(url: mediaPlaylistUrl);
      } catch (_) {}
      if (subRes == null || (subRes['statusCode'] as int? ?? 0) < 200 || (subRes['statusCode'] as int? ?? 0) >= 300) {
        subRes = await _nativeService.nativeHttpGet(
          url: mediaPlaylistUrl,
          headers: {
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
            'Sec-Fetch-Mode': 'cors',
            'Accept': '*/*',
          },
        );
      }

      final subCode = subRes?['statusCode'] as int? ?? 0;
      if (subCode >= 200 && subCode < 300) {
        mediaBody = subRes!['body'] as String? ?? '';
      } else {
        throw Exception('HLS Media Playlist HTTP $subCode');
      }

      if (mediaBody.contains('METHOD=SAMPLE-AES') || mediaBody.contains('skd://drm')) {
        throw Exception('DRM_PROTECTED: Ovaj video je zaštićen DRM enkripcijom.');
      }

      final mediaLines = mediaBody.split('\n').map((l) => l.trim()).toList();
      final segmentUris = <Uri>[];
      final baseUri = Uri.parse(mediaPlaylistUrl);
      Uri? initSegmentUri;

      for (final line in mediaLines) {
        if (line.startsWith('#EXT-X-MAP:')) {
          final uriMatch = RegExp(r'URI="([^"]+)"').firstMatch(line);
          if (uriMatch != null) {
            initSegmentUri = baseUri.resolve(uriMatch.group(1)!);
          }
        } else if (line.isNotEmpty && !line.startsWith('#')) {
          segmentUris.add(baseUri.resolve(line));
        }
      }

      if (segmentUris.isEmpty) {
        throw Exception('No playable video segments found in HLS stream.');
      }

      // Prepend fMP4 / CMAF initialization segment (init.mp4 / init.m4s)
      // containing essential ftyp and moov box headers required for MP4 playback
      if (initSegmentUri != null) {
        segmentUris.insert(0, initSegmentUri);
      }

      final bool isFmp4 = initSegmentUri != null ||
          segmentUris.any((u) => u.path.endsWith('.m4s') || u.path.endsWith('.mp4'));

      final safeName = _sanitizeFileName(realTitle);
      final timeStamp = DateTime.now().millisecondsSinceEpoch;
      final rawExt = isFmp4 ? 'mp4' : 'ts';
      final rawPath = '${targetDir.path}/${safeName}_${timeStamp}_raw.$rawExt';
      job.filePath = rawPath;
      final file = File(rawPath);
      if (file.existsSync()) file.deleteSync();

      _updateTask(
        task.id,
        (t) => t.copyWith(
          title: realTitle,
          thumbnailUrl: realThumb,
          duration: realDuration,
          resolution: actualResolution,
          format: 'MP4',
          platform: realPlatform,
          status: DownloadStatus.active,
        ),
      );

      int receivedBytes = 0;
      final stopwatch = Stopwatch()..start();
      final totalSegs = segmentUris.length;

      for (int i = 0; i < totalSegs; i++) {
        if (job.isCancelled) return;
        final segUriStr = segmentUris[i].toString();
        bool segSuccess = false;
        for (int retry = 0; retry < 3; retry++) {
          segSuccess = await _nativeService.nativeDownloadFile(
            url: segUriStr,
            outputPath: rawPath,
            append: true,
            headers: {
              'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
              'Sec-Fetch-Mode': 'cors',
            },
          );
          if (segSuccess) break;
          await Future.delayed(const Duration(milliseconds: 300));
        }

        if (!segSuccess) {
          throw Exception('Failed to download segment ${i + 1}/$totalSegs');
        }

        final currentSize = file.existsSync() ? file.lengthSync() : (receivedBytes + 250000);
        receivedBytes = currentSize;

        final prog = (i + 1) / totalSegs;
        final elapsedSec = (stopwatch.elapsedMilliseconds / 1000.0).clamp(0.1, 86400.0);
        final bytesPerSec = receivedBytes / elapsedSec;
        final mbPerSec = bytesPerSec / (1024 * 1024);
        final speedStr = mbPerSec >= 0.1
            ? '${mbPerSec.toStringAsFixed(1)} MB/s'
            : '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';

        final estTotalBytes = (receivedBytes / prog).round();
        final estTotalStr = _formatBytes(estTotalBytes);

        _updateTask(
          task.id,
          (t) => t.copyWith(
            progress: prog.clamp(0.01, 0.99),
            downloadedBytes: _formatBytes(receivedBytes),
            totalBytes: estTotalStr,
            sizeFormatted: estTotalStr,
            speed: speedStr,
            eta: '${i + 1}/$totalSegs parts',
          ),
        );

        _nativeService.updateNotificationProgress(
          title: realTitle,
          progress: (prog * 100).toInt(),
          speed: speedStr,
          eta: '${i + 1}/$totalSegs parts',
        );
      }

      client.close();
      _activeJobs.remove(task.id);

      _updateTask(
        task.id,
        (t) => t.copyWith(
          speed: "Finalizing...",
          eta: "Muxing clean MP4...",
          progress: 0.99,
        ),
      );

      final finalOutExt = (!task.isAudio && !settings.autoRemuxToMp4)
          ? settings.videoContainer.toLowerCase()
          : 'mp4';
      final finalMp4Name = '$safeName.$finalOutExt';
      String finalPath;
      if (!isCustom) {
        final platformDirName = settings.organizeByPlatform
            ? '/${_sanitizeFileName(realPlatform.replaceAll(' (Twitter)', ''))}'
            : '';
        final pubDir = Directory('/storage/emulated/0/Download/AllDown/$subFolder$platformDirName');
        if (!pubDir.existsSync()) {
          pubDir.createSync(recursive: true);
        }
        finalPath = '${pubDir.path}/$finalMp4Name';
      } else {
        finalPath = '${targetDir.path}/${safeName}_$timeStamp.$finalOutExt';
      }

      // Remux MPEG-TS chunks or fragmented MP4 into standard, cleanly indexed MP4 container
      bool remuxSuccess = false;
      if (settings.autoRemuxToMp4) {
        try {
          remuxSuccess = await _nativeService.remuxTsToMp4(
            inputPath: rawPath,
            outputPath: finalPath,
          );
        } catch (_) {}
      }

      if (!remuxSuccess || !File(finalPath).existsSync()) {
        // Fallback: copy raw stream if remuxing is disabled or fails
        try {
          File(rawPath).copySync(finalPath);
        } catch (_) {}
      }

      try {
        if (File(rawPath).existsSync() && rawPath != finalPath) {
          File(rawPath).deleteSync();
        }
      } catch (_) {}

      final finalFile = File(finalPath);
      final finalSize = finalFile.existsSync() ? finalFile.lengthSync() : receivedBytes;
      final finalSizeStr = _formatBytes(finalSize);

      _updateTask(
        task.id,
        (t) => t.copyWith(
          progress: 1.0,
          status: DownloadStatus.completed,
          downloadedBytes: finalSizeStr,
          totalBytes: finalSizeStr,
          sizeFormatted: finalSizeStr,
          speed: "0.0 MB/s",
          eta: "Completed",
        ),
      );

      _ref.read(mediaLibraryProvider.notifier).addItem(
        MediaItem(
          id: "lib_${task.id}",
          title: realTitle,
          channel: realChannel,
          duration: realDuration,
          thumbnailUrl: realThumb,
          localPath: finalPath,
          format: 'MP4',
          resolution: actualResolution,
          sizeFormatted: finalSizeStr,
          completedDateFormatted: "Completed Just Now",
          isAudio: task.isAudio,
          platform: realPlatform,
        ),
      );

      _retryCounts.remove(task.id);

      if (settings.notifyOnComplete) {
        _nativeService.showCompletionNotification(title: realTitle);
      }

      if (activeCount == 0) {
        _nativeService.stopForegroundService();
      } else {
        _promoteNextQueued();
      }
    } catch (e, stack) {
      await job.cancelAndClean(deleteFile: true);
      _activeJobs.remove(task.id);
      final errorMsg = e.toString();
      // ignore: avoid_print
      print('ALLDOWN_TASK_ERROR: $errorMsg\n$stack');
      if (errorMsg.contains('DRM_VIMEO') || errorMsg.contains('DRM_PROTECTED')) {
        _retryCounts.remove(task.id);
        _updateTask(
          task.id,
          (t) => t.copyWith(
            status: DownloadStatus.paused,
            speed: "0.0 MB/s",
            eta: "DRM zaštićeno (autor ne dopušta preuzimanje)",
          ),
        );
        return;
      }
      if (errorMsg.contains('INSTAGRAM_LOGIN_REQUIRED')) {
        _retryCounts.remove(task.id);
        _updateTask(
          task.id,
          (t) => t.copyWith(
            status: DownloadStatus.paused,
            speed: "0.0 MB/s",
            eta: "Instagram: prijava potrebna (uvezite cookies u postavkama)",
          ),
        );
        return;
      }
      final cleanMsg = errorMsg.replaceAll('Exception: ', '').trim();
      await _handleFailureOrRetry(task, settings, cleanMsg.isNotEmpty ? cleanMsg : "Stream error");
    }
  }

  /// Downloads a large media stream using parallel HTTP Range chunks (bypasses YouTube single-stream throttling)
  Future<void> _downloadChunkedUrlToFile({
    required String url,
    required int totalBytes,
    required File dest,
    required Map<String, String> headers,
    required _ActiveDownloadJob job,
    required void Function(int deltaBytes) onDeltaBytes,
    int chunkSize = 1024 * 1024, // 1 MB chunks
    int concurrency = 4,
  }) async {
    if (!dest.parent.existsSync()) {
      dest.parent.createSync(recursive: true);
    }
    final raf = dest.openSync(mode: FileMode.write);
    final client = http.Client();
    job.httpClient = client;

    try {
      final chunks = <(int, int)>[];
      for (int start = 0; start < totalBytes; start += chunkSize) {
        final end = (start + chunkSize - 1).clamp(start, totalBytes - 1);
        chunks.add((start, end));
      }

      int nextIndex = 0;
      Future<void> worker() async {
        while (!job.isCancelled) {
          final idx = nextIndex++;
          if (idx >= chunks.length) break;
          final (start, end) = chunks[idx];

          int attempts = 0;
          while (true) {
            if (job.isCancelled) return;
            try {
              final resp = await client.get(
                Uri.parse(url),
                headers: {
                  ...headers,
                  'Range': 'bytes=$start-$end',
                },
              ).timeout(const Duration(seconds: 15));

              if (resp.statusCode >= 400) {
                throw Exception('Chunk HTTP ${resp.statusCode}');
              }
              final bytes = resp.bodyBytes;
              raf.setPositionSync(start);
              raf.writeFromSync(bytes);
              onDeltaBytes(bytes.length);
              break;
            } catch (e) {
              attempts++;
              if (attempts >= 3 || job.isCancelled) rethrow;
              await Future.delayed(Duration(milliseconds: 250 * attempts));
            }
          }
        }
      }

      await Future.wait(List.generate(concurrency.clamp(1, chunks.length), (_) => worker()));
    } finally {
      try { raf.flushSync(); } catch (_) {}
      try { raf.closeSync(); } catch (_) {}
      client.close();
    }
  }

  Future<Map<String, dynamic>?> _resolveYouTubeVisionOs(String ytId) async {
    try {
      final wp = await http.get(
        Uri.parse('https://www.youtube.com/watch?v=$ytId'),
        headers: {
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
        },
      ).timeout(const Duration(seconds: 8));
      if (wp.statusCode >= 400) return null;

      final visitorData = RegExp(r'"visitorData"\s*:\s*"([^"]+)"').firstMatch(wp.body)?.group(1) ?? '';
      final apiKey = RegExp(r'"INNERTUBE_API_KEY"\s*:\s*"([^"]+)"').firstMatch(wp.body)?.group(1) ?? '';
      if (apiKey.isEmpty) return null;

      final res = await http.post(
        Uri.parse('https://www.youtube.com/youtubei/v1/player?key=$apiKey&prettyPrint=false'),
        headers: {
          'Content-Type': 'application/json',
          'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15',
          if (visitorData.isNotEmpty) 'X-Goog-Visitor-Id': visitorData,
        },
        body: jsonEncode({
          'videoId': ytId,
          'context': {
            'client': {
              'clientName': 'VISIONOS',
              'clientVersion': '0.1',
              'deviceMake': 'Apple',
              'deviceModel': 'RealityDevice14,1',
              'osName': 'visionOS',
              'osVersion': '1.3.21O771',
              'visitorData': visitorData,
              'hl': 'en',
              'gl': 'US',
            },
          },
        }),
      ).timeout(const Duration(seconds: 10));

      if (res.statusCode >= 400) return null;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      if (data['playabilityStatus']?['status'] != 'OK') return null;

      final sd = data['streamingData'] as Map<String, dynamic>?;
      if (sd == null) return null;
      final adaptive = (sd['adaptiveFormats'] as List?) ?? [];
      final formats = (sd['formats'] as List?) ?? [];

      final videos = <Map<String, dynamic>>[];
      final audios = <Map<String, dynamic>>[];

      for (final f in [...adaptive, ...formats]) {
        final url = f['url'] as String?;
        if (url == null || url.isEmpty) continue;
        final mime = (f['mimeType'] as String? ?? '');
        final bitrate = (f['bitrate'] as num?)?.toInt() ?? 0;
        final contentLength = int.tryParse(f['contentLength']?.toString() ?? '') ?? 0;

        if (mime.startsWith('video/')) {
          final height = (f['height'] as num?)?.toInt() ?? 0;
          if (height <= 0) continue;
          videos.add({
            'url': url,
            'mime': mime,
            'height': height,
            'bitrate': bitrate,
            'contentLength': contentLength,
            'quality': f['qualityLabel'] as String? ?? '${height}p',
          });
        } else if (mime.startsWith('audio/')) {
          audios.add({
            'url': url,
            'mime': mime,
            'bitrate': bitrate,
            'contentLength': contentLength,
          });
        }
      }

      if (videos.isEmpty && audios.isEmpty) return null;
      final details = data['videoDetails'] as Map<String, dynamic>?;
      return {
        'title': details?['title'] as String? ?? '',
        'author': details?['author'] as String? ?? '',
        'duration': int.tryParse(details?['lengthSeconds']?.toString() ?? '') ?? 0,
        'videos': videos,
        'audios': audios,
      };
    } catch (_) {
      return null;
    }
  }

  Future<StreamManifest> _fetchYoutubeManifestWithFallback(YoutubeExplode yt, String ytId) async {
    final clientSets = <List<YoutubeApiClient>>[
      [YoutubeApiClient.androidSdkless, YoutubeApiClient.ios],
      [YoutubeApiClient.tv, YoutubeApiClient.safari],
      [YoutubeApiClient.mweb, YoutubeApiClient.android],
    ];

    Object? lastError;
    for (final clients in clientSets) {
      try {
        final manifest = await yt.videos.streamsClient
            .getManifest(ytId, requireWatchPage: false, ytClients: clients)
            .timeout(const Duration(seconds: 10));
        if (manifest.streams.isNotEmpty) {
          return manifest;
        }
      } catch (e) {
        lastError = e;
      }
    }

    try {
      final manifest = await yt.videos.streamsClient
          .getManifest(ytId, requireWatchPage: true)
          .timeout(const Duration(seconds: 12));
      if (manifest.streams.isNotEmpty) {
        return manifest;
      }
    } catch (e) {
      lastError = e;
    }

    throw Exception('YouTube manifest failed: ${lastError ?? "No streams available"}');
  }

  Future<void> _downloadDualStreamsAndMux({
    required _ActiveDownloadJob job,
    required DownloadTask task,
    required Stream<List<int>> videoStream,
    required int videoBytes,
    required String videoExt,
    required Stream<List<int>> audioStream,
    required int audioBytes,
    required String audioExt,
    required Directory targetDir,
    required bool isCustom,
    required String subFolder,
    required AppSettings settings,
    required String realTitle,
    required String realChannel,
    required String realThumb,
    required String realDuration,
    required String actualResolution,
    required String realPlatform,
  }) async {
    final safeName = _sanitizeFileName(realTitle);
    final vTemp = File('${targetDir.path}/.mux_v_${task.id}.$videoExt');
    final aTemp = File('${targetDir.path}/.mux_a_${task.id}.$audioExt');
    final outPath = '${targetDir.path}/${safeName}_${DateTime.now().millisecondsSinceEpoch}.mp4';
    final totalCombined = videoBytes + audioBytes;
    final totalFormatted = totalCombined > 0 ? _formatBytes(totalCombined) : task.totalBytes;

    _updateTask(
      task.id,
      (t) => t.copyWith(
        title: realTitle,
        thumbnailUrl: realThumb,
        duration: realDuration,
        resolution: actualResolution,
        format: 'MP4',
        platform: realPlatform,
        sizeFormatted: totalFormatted,
        totalBytes: totalFormatted,
        status: DownloadStatus.active,
      ),
    );

    final stopwatch = Stopwatch()..start();
    int lastUpdateMs = 0;
    int receivedTotal = 0;

    Future<void> writeStreamToFile(Stream<List<int>> stream, File dest, double baseProg, double spanProg) async {
      final sink = dest.openWrite();
      job.fileSink = sink;
      final completer = Completer<void>();
      job.subscription = stream.listen(
        (chunk) {
          sink.add(chunk);
          receivedTotal += chunk.length;
          final nowMs = stopwatch.elapsedMilliseconds;
          if (nowMs - lastUpdateMs >= 350) {
            lastUpdateMs = nowMs;
            final prog = totalCombined > 0
                ? (receivedTotal / totalCombined * 0.90).clamp(0.02, 0.90)
                : baseProg;
            final elapsedSec = (nowMs / 1000.0).clamp(0.1, 86400.0);
            final bytesPerSec = receivedTotal / elapsedSec;
            final mbPerSec = bytesPerSec / (1024 * 1024);
            final speedStr = mbPerSec >= 0.1
                ? '${mbPerSec.toStringAsFixed(1)} MB/s'
                : '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
            _nativeService.updateNotificationProgress(
              title: realTitle,
              progress: (prog * 100).toInt(),
              speed: speedStr,
              eta: 'Downloading 4K...',
            );
            _updateTask(
              task.id,
              (t) => t.copyWith(
                progress: prog,
                downloadedBytes: _formatBytes(receivedTotal),
                speed: speedStr,
                eta: 'Downloading 4K...',
              ),
            );
          }
        },
        onDone: () async {
          await sink.flush();
          await sink.close();
          if (!completer.isCompleted) completer.complete();
        },
        onError: (e) async {
          await sink.flush();
          await sink.close();
          if (!completer.isCompleted) completer.completeError(e);
        },
        cancelOnError: true,
      );
      await completer.future;
    }

    try {
      await writeStreamToFile(videoStream, vTemp, 0.05, 0.65);
      if (job.isCancelled) return;
      await writeStreamToFile(audioStream, aTemp, 0.70, 0.20);
      if (job.isCancelled) return;

      _updateTask(
        task.id,
        (t) => t.copyWith(
          progress: 0.94,
          status: DownloadStatus.converting,
          speed: 'Muxing...',
          eta: 'Merging Video + Audio',
        ),
      );

      final muxOk = await VideoEditorService.muxVideoAndAudio(
        videoPath: vTemp.path,
        audioPath: aTemp.path,
        outputPath: outPath,
      );

      try { if (vTemp.existsSync()) vTemp.deleteSync(); } catch (_) {}
      try { if (aTemp.existsSync()) aTemp.deleteSync(); } catch (_) {}

      if (!muxOk || !File(outPath).existsSync()) {
        throw Exception('Video + Audio muxing failed');
      }

      job.yt?.close();
      job.httpClient?.close();
      _activeJobs.remove(task.id);

      final finalSize = File(outPath).lengthSync();
      final finalSizeStr = _formatBytes(finalSize);

      if (!isCustom) {
        try {
          final platformDirName = settings.organizeByPlatform
              ? '/${_sanitizeFileName(realPlatform.replaceAll(' (Twitter)', ''))}'
              : '';
          final pubDir = Directory('/storage/emulated/0/Download/AllDown/$subFolder$platformDirName');
          if (!pubDir.existsSync()) pubDir.createSync(recursive: true);
          File(outPath).copySync('${pubDir.path}/$safeName.mp4');
        } catch (_) {}
      }

      _updateTask(
        task.id,
        (t) => t.copyWith(
          progress: 1.0,
          status: DownloadStatus.completed,
          downloadedBytes: finalSizeStr,
          totalBytes: finalSizeStr,
          sizeFormatted: finalSizeStr,
          speed: '0.0 MB/s',
          eta: 'Completed',
        ),
      );

      _ref.read(mediaLibraryProvider.notifier).addItem(
        MediaItem(
          id: 'lib_${task.id}',
          title: realTitle,
          channel: realChannel,
          duration: realDuration,
          thumbnailUrl: realThumb,
          localPath: outPath,
          format: 'MP4',
          resolution: actualResolution,
          sizeFormatted: finalSizeStr,
          completedDateFormatted: 'Completed Just Now',
          isAudio: false,
          platform: realPlatform,
        ),
      );

      _retryCounts.remove(task.id);
      if (settings.notifyOnComplete) {
        _nativeService.showCompletionNotification(title: realTitle);
      }
      _promoteNextQueued();
      if (activeCount == 0) {
        _nativeService.stopForegroundService();
      }
    } catch (e) {
      try { if (vTemp.existsSync()) vTemp.deleteSync(); } catch (_) {}
      try { if (aTemp.existsSync()) aTemp.deleteSync(); } catch (_) {}
      rethrow;
    }
  }

  void pauseAll() {
    for (final entry in _activeJobs.entries) {
      entry.value.subscription?.pause();
    }
    state = state.map((t) {
      if (t.status == DownloadStatus.active || t.status == DownloadStatus.converting) {
        return t.copyWith(status: DownloadStatus.paused, speed: "0.0 MB/s", eta: "Paused");
      }
      return t;
    }).toList();
    _storage.saveQueue(state);
    _nativeService.stopForegroundService();
  }

  void resumeAll() {
    for (final t in state) {
      if (t.status == DownloadStatus.paused) {
        resumeTask(t.id);
      }
    }
  }

  void clearFinished() {
    state = state.where((t) => t.status != DownloadStatus.completed).toList();
    _storage.saveQueue(state);
  }

  @override
  void dispose() {
    for (final job in _activeJobs.values) {
      job.cancelAndClean();
    }
    super.dispose();
  }
}
