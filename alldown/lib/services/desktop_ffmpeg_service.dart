import 'dart:io';

/// Native Windows/Desktop FFmpeg wrapper.
///
/// Looks for `ffmpeg.exe` next to the running executable first, then falls
/// back to the system PATH (`where` / `which`).
class DesktopFfmpegService {
  DesktopFfmpegService._();

  static String? _cachedPath;

  static Future<String?> findFfmpeg() async {
    if (_cachedPath != null) {
      return _cachedPath!.isEmpty ? null : _cachedPath;
    }

    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final sep = Platform.pathSeparator;
      final sibling = File('$exeDir${sep}ffmpeg${Platform.isWindows ? '.exe' : ''}');
      if (sibling.existsSync()) {
        _cachedPath = sibling.path;
        return _cachedPath;
      }
    } catch (_) {}

    try {
      final command = Platform.isWindows ? 'where' : 'which';
      final result = await Process.run(command, ['ffmpeg']);
      if (result.exitCode == 0) {
        final first = (result.stdout as String)
            .split(RegExp(r'\r?\n'))
            .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '')
            .trim();
        if (first.isNotEmpty) {
          _cachedPath = first;
          return _cachedPath;
        }
      }
    } catch (_) {}

    _cachedPath = '';
    return null;
  }

  static Future<bool> muxVideoAndAudio({
    required String videoPath,
    required String audioPath,
    required String outputPath,
  }) async {
    await _ensureDir(outputPath);

    if (await _run([
      '-y',
      '-i', videoPath,
      '-i', audioPath,
      '-map', '0:v:0',
      '-map', '1:a:0',
      '-c', 'copy',
      '-shortest',
      outputPath,
    ])) {
      return true;
    }

    return await _run([
      '-y',
      '-i', videoPath,
      '-i', audioPath,
      '-map', '0:v:0',
      '-map', '1:a:0',
      '-c:v', 'copy',
      '-c:a', 'aac',
      '-shortest',
      outputPath,
    ]);
  }

  static Future<bool> trimVideo({
    required String inputPath,
    required String outputPath,
    required int startMs,
    required int endMs,
  }) async {
    await _ensureDir(outputPath);
    final start = _seconds(startMs);
    final end = _seconds(endMs);

    if (await _run([
      '-y',
      '-ss', start,
      '-to', end,
      '-i', inputPath,
      '-c', 'copy',
      outputPath,
    ])) {
      return true;
    }

    return await _run([
      '-y',
      '-ss', start,
      '-to', end,
      '-i', inputPath,
      '-c:v', 'libx264',
      '-c:a', 'aac',
      outputPath,
    ]);
  }

  static Future<bool> cropVideo({
    required String inputPath,
    required String outputPath,
    required int startMs,
    required int endMs,
    required String cropRatio,
  }) async {
    await _ensureDir(outputPath);
    final filter = _cropFilter(cropRatio);
    if (filter.isEmpty) {
      return trimVideo(
        inputPath: inputPath,
        outputPath: outputPath,
        startMs: startMs,
        endMs: endMs,
      );
    }

    final args = <String>[
      '-y',
      '-ss', _seconds(startMs),
      '-to', _seconds(endMs),
      '-i', inputPath,
      '-vf', filter,
      '-c:v', 'libx264',
      '-preset', 'veryfast',
      '-c:a', 'copy',
      outputPath,
    ];
    if (await _run(args)) return true;

    return await _run([
      '-y',
      '-ss', _seconds(startMs),
      '-to', _seconds(endMs),
      '-i', inputPath,
      '-vf', filter,
      '-c:v', 'libx264',
      '-preset', 'veryfast',
      '-c:a', 'aac',
      outputPath,
    ]);
  }

  static Future<bool> createGif({
    required String inputPath,
    required String outputPath,
    required int startMs,
    required int endMs,
    int fps = 10,
    int maxWidth = 420,
  }) async {
    await _ensureDir(outputPath);
    return await _run([
      '-y',
      '-ss', _seconds(startMs),
      '-to', _seconds(endMs),
      '-i', inputPath,
      '-filter_complex',
      'fps=$fps,scale=$maxWidth:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse',
      '-an',
      outputPath,
    ]);
  }

  static Future<bool> extractAudio({
    required String inputPath,
    required String outputPath,
    required int startMs,
    required int endMs,
  }) async {
    await _ensureDir(outputPath);
    return await _run([
      '-y',
      '-ss', _seconds(startMs),
      '-to', _seconds(endMs),
      '-i', inputPath,
      '-vn',
      '-c:a', 'aac',
      '-b:a', '192k',
      outputPath,
    ]);
  }

  static Future<bool> _run(List<String> args) async {
    final exe = await findFfmpeg();
    if (exe == null) return false;
    try {
      final result = await Process.run(exe, args);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _ensureDir(String filePath) async {
    final dir = File(filePath).parent;
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
  }

  static String _seconds(int ms) => (ms.clamp(0, 86400000) / 1000.0).toStringAsFixed(3);

  static String _cropFilter(String ratio) {
    switch (ratio) {
      case '1:1':
        return 'crop=min(iw\\,ih):min(iw\\,ih)';
      case '9:16':
        return 'crop=ih*9/16:ih:(iw-ih*9/16)/2:0';
      case '16:9':
        return 'crop=iw:iw*9/16:0:(ih-iw*9/16)/2';
      case '4:5':
        return 'crop=ih*4/5:ih:(iw-ih*4/5)/2:0';
      default:
        return '';
    }
  }
}
