import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/features/asr/data/local_asr_model_store.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';

/// Factory tạo bản IO cho các nền tảng native (`dart.library.io`).
LocalAsrModelStore createLocalAsrModelStore() => LocalAsrModelStoreIo();

/// Kho quản lý mô hình TinyASR cục bộ trên thiết bị native (Linux, Android, iOS, macOS, Windows).
class LocalAsrModelStoreIo implements LocalAsrModelStore {
  LocalAsrModelStoreIo({
    Future<String> Function()? modelsDirResolver,
    http.Client? httpClient,
  }) : _resolveModelsDir = modelsDirResolver,
       _injectedClient = httpClient;

  static const int _minReadyFileBytes = 1024;
  static const Duration _lanConnectTimeout = Duration(seconds: 15);
  static const Duration _lanChunkTimeout = Duration(seconds: 30);
  static const Duration _hfConnectTimeout = Duration(seconds: 25);
  static const Duration _hfChunkTimeout = Duration(seconds: 45);
  static const int _progressThrottleMs = 150;

  final Future<String> Function()? _resolveModelsDir;
  final http.Client? _injectedClient;

  @override
  bool get isSupported => true;

  @override
  Future<String> getModelsDirPath() async {
    final resolver = _resolveModelsDir;
    if (resolver != null) return resolver();
    final supportDir = await getApplicationSupportDirectory();
    return '${supportDir.path}${Platform.pathSeparator}tinyasr';
  }

  @override
  Future<String> loadPreferredLanguage() async {
    final data = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    final raw = data['language'];
    if (raw is String) {
      final pack = findLocalAsrModel(raw);
      if (pack != null) return pack.code;
    }
    return kLocalAsrDefaultLanguage;
  }

  @override
  Future<void> savePreferredLanguage(String code) async {
    final pack = findLocalAsrModel(code);
    if (pack == null) {
      throw ArgumentError.value(
        code,
        'code',
        'Ngôn ngữ TinyASR không được hỗ trợ',
      );
    }
    final existing = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    await LocalConfigStore.writeJson(kLocalAsrPrefsFile, <String, dynamic>{
      ...existing,
      'language': pack.code,
    });
  }

  @override
  Future<AsrExecutionMode?> loadPreferredMode() async {
    final data = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    final raw = data['mode'];
    return raw is String ? AsrExecutionMode.tryParse(raw) : null;
  }

  @override
  Future<void> savePreferredMode(AsrExecutionMode mode) async {
    final existing = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    await LocalConfigStore.writeJson(kLocalAsrPrefsFile, <String, dynamic>{
      ...existing,
      'mode': mode.name,
    });
  }

  @override
  Future<AsrStatus> buildStatus({
    required bool downloading,
    String downloadLanguage = '',
    String downloadStage = '',
    double downloadProgress = 0.0,
    int downloadedBytes = 0,
    int totalBytes = 0,
    String error = '',
  }) async {
    final lang = await loadPreferredLanguage();
    final pack = findLocalAsrModel(lang) ?? kLocalAsrModels.first;
    final dirPath = await getModelsDirPath();
    final vadInstalled = await _isFileReady(
      _joinPath(dirPath, kLocalVadFileName),
    );

    final installedByFile = <String, bool>{};
    for (final spec in kLocalAsrModels) {
      if (!installedByFile.containsKey(spec.fileName)) {
        installedByFile[spec.fileName] = await _isFileReady(
          _joinPath(dirPath, spec.fileName),
        );
      }
    }

    final models = <AsrModelInfo>[
      for (final spec in kLocalAsrModels)
        AsrModelInfo(
          code: spec.code,
          label: spec.label,
          fileName: spec.fileName,
          sizeMb: spec.sizeMb,
          installed: installedByFile[spec.fileName] ?? false,
        ),
    ];

    final ready = vadInstalled && (installedByFile[pack.fileName] ?? false);
    final double effectiveProgress;
    if (downloading) {
      if (downloadProgress > 0.0) {
        effectiveProgress = downloadProgress.clamp(0.0, 1.0);
      } else if (totalBytes > 0) {
        effectiveProgress = (downloadedBytes / totalBytes).clamp(0.0, 1.0);
      } else {
        effectiveProgress = 0.0;
      }
    } else if (ready) {
      effectiveProgress = 1.0;
    } else {
      effectiveProgress = 0.0;
    }

    return AsrStatus(
      language: pack.code,
      languageLabel: pack.label,
      ready: ready,
      vadInstalled: vadInstalled,
      downloading: downloading,
      downloadLanguage: downloadLanguage,
      downloadStage: downloadStage,
      downloadProgress: effectiveProgress,
      downloadedBytes: downloadedBytes,
      totalBytes: totalBytes,
      error: error,
      sampleRate: kLocalAsrSampleRate,
      models: models,
    );
  }

  @override
  Future<({String asrPath, String vadPath})?> resolveInstalledPaths(
    String language,
  ) async {
    final pack = findLocalAsrModel(language);
    if (pack == null) return null;
    final dirPath = await getModelsDirPath();
    final vadPath = _joinPath(dirPath, kLocalVadFileName);
    final asrPath = _joinPath(dirPath, pack.fileName);
    final vadOk = await _isFileReady(vadPath);
    final asrOk = await _isFileReady(asrPath);
    if (!vadOk || !asrOk) return null;
    return (asrPath: asrPath, vadPath: vadPath);
  }

  @override
  Future<void> ensureModelDownloaded({
    required String language,
    String serverAddress = '',
    required void Function(
      String stage,
      double progress,
      int downloadedBytes,
      int totalBytes,
    )
    onProgress,
  }) async {
    final pack = findLocalAsrModel(language);
    if (pack == null) {
      throw ArgumentError.value(
        language,
        'language',
        'Ngôn ngữ TinyASR không được hỗ trợ',
      );
    }

    final dirPath = await getModelsDirPath();
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    final vadPath = _joinPath(dirPath, kLocalVadFileName);
    final modelPath = _joinPath(dirPath, pack.fileName);
    final needVad = !await _isFileReady(vadPath);
    final needModel = !await _isFileReady(modelPath);

    if (!needVad && !needModel) {
      onProgress('', 1.0, 0, 0);
      return;
    }

    final estVadBytes = needVad ? kLocalVadApproxBytes : 0;
    final estModelBytes = needModel ? pack.approxBytes : 0;
    var baseDownloaded = 0;

    onProgress(
      'Đang kết nối tải mô hình ${pack.label}…',
      0.0,
      0,
      estVadBytes + estModelBytes,
    );

    final ownsClient = _injectedClient == null;
    final client = _injectedClient ?? http.Client();
    try {
      if (needVad) {
        final vadDownloaded = await _downloadSingleModelFile(
          client: client,
          fileName: kLocalVadFileName,
          archiveName: kLocalVadArchiveName,
          destPath: vadPath,
          lanStage: 'Đang tải bộ lọc giọng nói Silero VAD từ máy chủ…',
          hfStage: 'Đang tải bộ lọc giọng nói Silero VAD…',
          serverAddress: serverAddress,
          baseDownloaded: baseDownloaded,
          remainingOtherBytes: estModelBytes,
          approxThisBytes: kLocalVadApproxBytes,
          onProgress: onProgress,
        );
        baseDownloaded += vadDownloaded;
      }

      if (needModel) {
        final modelDownloaded = await _downloadSingleModelFile(
          client: client,
          fileName: pack.fileName,
          archiveName: pack.archiveName,
          destPath: modelPath,
          lanStage: 'Đang tải mô hình TinyASR (${pack.label}) từ máy chủ…',
          hfStage: 'Đang tải mô hình TinyASR (${pack.label})…',
          serverAddress: serverAddress,
          baseDownloaded: baseDownloaded,
          remainingOtherBytes: 0,
          approxThisBytes: pack.approxBytes,
          onProgress: onProgress,
        );
        baseDownloaded += modelDownloaded;
      }

      onProgress('', 1.0, baseDownloaded, baseDownloaded);
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  Future<int> _downloadSingleModelFile({
    required http.Client client,
    required String fileName,
    required String archiveName,
    required String destPath,
    required String lanStage,
    required String hfStage,
    required String serverAddress,
    required int baseDownloaded,
    required int remainingOtherBytes,
    required int approxThisBytes,
    required void Function(
      String stage,
      double progress,
      int downloadedBytes,
      int totalBytes,
    )
    onProgress,
  }) async {
    final trimmedServer = serverAddress.trim();
    if (trimmedServer.isNotEmpty) {
      final lanBytes = await _tryDownloadFromLan(
        serverAddress: trimmedServer,
        fileName: fileName,
        destPath: destPath,
        stage: lanStage,
        baseDownloaded: baseDownloaded,
        remainingOtherBytes: remainingOtherBytes,
        approxThisBytes: approxThisBytes,
        onProgress: onProgress,
      );
      if (lanBytes != null) {
        return lanBytes;
      }
    }

    return _downloadAndGunzipFromHuggingFace(
      client: client,
      fileName: fileName,
      archiveName: archiveName,
      destPath: destPath,
      stage: hfStage,
      baseDownloaded: baseDownloaded,
      remainingOtherBytes: remainingOtherBytes,
      approxThisBytes: approxThisBytes,
      onProgress: onProgress,
    );
  }

  /// Thử tải thẳng tệp đã giải nén từ máy chủ LAN (`/api/asr/files/:name`).
  /// Trả về số byte đã tải nếu thành công, hoặc `null` để chuyển sang dự phòng HuggingFace.
  Future<int?> _tryDownloadFromLan({
    required String serverAddress,
    required String fileName,
    required String destPath,
    required String stage,
    required int baseDownloaded,
    required int remainingOtherBytes,
    required int approxThisBytes,
    required void Function(
      String stage,
      double progress,
      int downloadedBytes,
      int totalBytes,
    )
    onProgress,
  }) async {
    final partFile = File('$destPath.part');
    try {
      final uri = Uri.parse(
        '${normalizeBaseUrl(serverAddress)}/api/asr/files/$fileName',
      );
      final resp = await httpOpenStream(uri).timeout(_lanConnectTimeout);
      if (resp.statusCode != 200) {
        await resp.stream.drain<void>();
        return null;
      }

      final contentLength = resp.contentLength ?? 0;
      var totalBytes =
          baseDownloaded +
          (contentLength > 0 ? contentLength : approxThisBytes) +
          remainingOtherBytes;
      onProgress(
        stage,
        _progressOf(baseDownloaded, totalBytes),
        baseDownloaded,
        totalBytes,
      );

      final fileDownloaded = await _streamToFile(
        stream: resp.stream.timeout(_lanChunkTimeout),
        targetFile: partFile,
        onChunk: (downloaded) {
          final current = baseDownloaded + downloaded;
          totalBytes = math.max(totalBytes, current + remainingOtherBytes);
          onProgress(
            stage,
            _progressOf(current, totalBytes),
            current,
            totalBytes,
          );
        },
      );

      if (!await _isFileReady(partFile.path)) {
        await _deleteQuietly(partFile);
        return null;
      }

      await _atomicRename(partFile, File(destPath));
      final current = baseDownloaded + fileDownloaded;
      totalBytes = math.max(totalBytes, current + remainingOtherBytes);
      onProgress(
        stage,
        _progressOf(current, totalBytes),
        current,
        totalBytes,
      );
      return fileDownloaded;
    } catch (_) {
      await _deleteQuietly(partFile);
      return null;
    }
  }

  /// Tải tệp nén `.gz` từ HuggingFace bằng `package:http`, giải nén nguyên tử sang [destPath].
  Future<int> _downloadAndGunzipFromHuggingFace({
    required http.Client client,
    required String fileName,
    required String archiveName,
    required String destPath,
    required String stage,
    required int baseDownloaded,
    required int remainingOtherBytes,
    required int approxThisBytes,
    required void Function(
      String stage,
      double progress,
      int downloadedBytes,
      int totalBytes,
    )
    onProgress,
  }) async {
    final gzPartFile = File('$destPath.gz.part');
    final tmpFile = File('$destPath.tmp');
    final url = '$kHfTinyAsrModelsBaseUrl/$archiveName';
    final uri = Uri.parse(url);

    try {
      final req = http.Request('GET', uri)
        ..headers['user-agent'] = 'muop-agent-app/tinyasr'
        ..followRedirects = true
        ..maxRedirects = 10;

      final resp = await client.send(req).timeout(_hfConnectTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        await resp.stream.drain<void>();
        throw HttpException(
          'Máy chủ mô hình trả mã lỗi HTTP ${resp.statusCode} cho $archiveName',
          uri: uri,
        );
      }

      final contentLength = resp.contentLength ?? 0;
      var totalBytes =
          baseDownloaded +
          (contentLength > 0 ? contentLength : approxThisBytes) +
          remainingOtherBytes;
      onProgress(
        stage,
        _progressOf(baseDownloaded, totalBytes),
        baseDownloaded,
        totalBytes,
      );

      final fileDownloaded = await _streamToFile(
        stream: resp.stream.timeout(_hfChunkTimeout),
        targetFile: gzPartFile,
        onChunk: (downloaded) {
          final current = baseDownloaded + downloaded;
          totalBytes = math.max(totalBytes, current + remainingOtherBytes);
          onProgress(
            stage,
            _progressOf(current, totalBytes),
            current,
            totalBytes,
          );
        },
      );

      final current = baseDownloaded + fileDownloaded;
      totalBytes = math.max(totalBytes, current + remainingOtherBytes);
      onProgress(
        'Đang giải nén mô hình…',
        _progressOf(current, totalBytes),
        current,
        totalBytes,
      );

      await _gunzipToFile(gzPartFile, tmpFile);
      if (!await _isFileReady(tmpFile.path)) {
        throw StateError('Tệp mô hình giải nén bị rỗng hoặc hỏng ($fileName).');
      }

      await _atomicRename(tmpFile, File(destPath));
      return fileDownloaded;
    } catch (_) {
      await _deleteQuietly(tmpFile);
      rethrow;
    } finally {
      await _deleteQuietly(gzPartFile);
    }
  }

  Future<int> _streamToFile({
    required Stream<List<int>> stream,
    required File targetFile,
    required void Function(int fileDownloaded) onChunk,
  }) async {
    final sink = targetFile.openWrite();
    var downloaded = 0;
    final stopwatch = Stopwatch()..start();
    try {
      await for (final chunk in stream) {
        if (chunk.isEmpty) continue;
        sink.add(chunk);
        downloaded += chunk.length;
        if (stopwatch.elapsedMilliseconds >= _progressThrottleMs) {
          stopwatch.reset();
          onChunk(downloaded);
        }
      }
      await sink.flush();
      await sink.close();
      onChunk(downloaded);
      return downloaded;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      await _deleteQuietly(targetFile);
      rethrow;
    }
  }

  Future<void> _gunzipToFile(File gzSource, File outFile) async {
    final sink = outFile.openWrite();
    try {
      await for (final chunk
          in gzSource.openRead().transform(GZipCodec().decoder)) {
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  Future<void> _atomicRename(File source, File target) async {
    try {
      await source.rename(target.path);
    } catch (_) {
      if (await target.exists()) {
        await target.delete();
      }
      await source.rename(target.path);
    }
  }

  Future<bool> _isFileReady(String path) async {
    try {
      final stat = await FileStat.stat(path);
      return stat.type == FileSystemEntityType.file &&
          stat.size > _minReadyFileBytes;
    } catch (_) {
      return false;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static String _joinPath(String dir, String fileName) =>
      '$dir${Platform.pathSeparator}$fileName';

  static double _progressOf(int downloaded, int total) {
    if (total <= 0) return 0.0;
    return (downloaded / total).clamp(0.0, 1.0);
  }
}
