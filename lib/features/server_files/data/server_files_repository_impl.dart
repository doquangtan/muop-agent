import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/sftp/data/download_saver.dart';
import 'package:muop_agent/features/sftp/data/local_sftp.dart';
import 'package:muop_agent/features/sftp/data/sftp_transfers.dart';
import 'package:muop_agent/features/sftp/domain/sftp_entities.dart';

/// Hàm gửi HTTP có thể tiêm khi kiểm thử đơn vị (mặc định gọi [httpRequest]).
typedef ServerFilesHttpRequest = Future<HttpReply> Function(
  String method,
  Uri uri, {
  Object? json,
  Duration timeout,
});

/// Duyệt và tải file của máy server qua API SFTP chung ("Máy này"): không còn endpoint file riêng.
/// Đọc nội dung, diff git và phân trang dòng vẫn đi qua `/api/files/*` vì cần git (SFTP không có).
class ServerFilesRepositoryImpl implements ServerFilesRepository {
  ServerFilesRepositoryImpl(
    this._local,
    this._transfers, {
    ServerFilesHttpRequest? request,
  }) : _request = request ?? _defaultRequest;

  final LocalSftp _local;
  final SftpTransfers _transfers;
  final ServerFilesHttpRequest _request;

  static Future<HttpReply> _defaultRequest(
    String method,
    Uri uri, {
    Object? json,
    Duration timeout = const Duration(seconds: 15),
  }) =>
      httpRequest(method, uri, json: json, timeout: timeout);

  /// Duyệt thư mục trên "Máy này" (`/api/sftp/list` với phiên của máy này)
  @override
  Future<ServerDirListResponse> fetchServerDirectory({
    required String address,
    required String path,
    bool showHidden = false,
  }) async {
    final reply = await _local.run(
      address,
      (sid) => _local.repo.list(address, sid, path),
    );
    if (!reply.ok) {
      return ServerDirListResponse(
        ok: false,
        currentPath: path,
        parentPath: '',
        entries: const [],
        error: reply.error,
      );
    }
    final entries = reply.entries
        .where((e) => showHidden || !e.name.startsWith('.'))
        .map(_toFileEntry)
        .toList();
    return ServerDirListResponse(
      ok: true,
      currentPath: path,
      parentPath: sftpParentOf(path),
      entries: entries,
    );
  }

  static ServerFileEntry _toFileEntry(SftpEntry e) {
    final unix = e.modifiedUnix;
    return ServerFileEntry(
      name: e.name,
      path: e.path,
      isDir: e.isDir,
      size: e.size,
      modifiedAt: unix != null
          ? DateTime.fromMillisecondsSinceEpoch(unix * 1000)
          : DateTime.fromMillisecondsSinceEpoch(0),
      permissions: e.mode,
    );
  }

  /// Đọc nội dung tệp và Git Diff trên Rust Server (`/api/files/read`)
  @override
  Future<ServerFileReadResponse> readServerFile({
    required String address,
    required String path,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/files/read').replace(
        queryParameters: {'path': path},
      );
      final reply = await _request('GET', uri, timeout: const Duration(seconds: 8));
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      return ServerFileReadResponse.fromJson(map);
    } catch (e) {
      return ServerFileReadResponse(
        ok: false,
        path: path,
        name: path.split('/').last,
        size: 0,
        isBinary: false,
        content: '',
        gitDiff: '',
        error: '$e',
      );
    }
  }

  Future<ServerFileOpResult> _postFileOp({
    required String address,
    required String endpoint,
    required Map<String, dynamic> body,
    required String fallbackPath,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl$endpoint');
      final reply = await _request(
        'POST',
        uri,
        json: body,
        timeout: timeout,
      );
      if (reply.text.trim().isEmpty) {
        return ServerFileOpResult.networkError(
          path: fallbackPath,
          error:
              'Không kết nối được máy chủ: phản hồi rỗng (HTTP ${reply.status})',
        );
      }
      final decoded = jsonDecode(reply.text);
      if (decoded is! Map) {
        return ServerFileOpResult.networkError(
          path: fallbackPath,
          error: 'Không kết nối được máy chủ: dữ liệu phản hồi không hợp lệ',
        );
      }
      final parsed =
          ServerFileOpResult.fromJson(Map<String, dynamic>.from(decoded));
      final resolvedPath = parsed.path.isNotEmpty ? parsed.path : fallbackPath;
      if (reply.status >= 400 && !parsed.ok && parsed.error.isEmpty) {
        return ServerFileOpResult(
          ok: false,
          path: resolvedPath,
          error: 'Không kết nối được máy chủ (HTTP ${reply.status})',
          errorCode: parsed.errorCode.isNotEmpty ? parsed.errorCode : 'network',
          conflict: parsed.conflict,
          trashed: parsed.trashed,
          size: parsed.size,
          mtimeMs: parsed.mtimeMs,
        );
      }
      if (resolvedPath != parsed.path) {
        return ServerFileOpResult(
          ok: parsed.ok,
          path: resolvedPath,
          error: parsed.error,
          errorCode: parsed.errorCode,
          conflict: parsed.conflict,
          trashed: parsed.trashed,
          size: parsed.size,
          mtimeMs: parsed.mtimeMs,
        );
      }
      return parsed;
    } catch (e) {
      return ServerFileOpResult.networkError(
        path: fallbackPath,
        error: 'Không kết nối được máy chủ: $e',
      );
    }
  }

  /// Ghi nội dung tệp trên máy chủ (`POST /api/files/write`)
  @override
  Future<ServerFileOpResult> writeServerFile({
    required String address,
    required String path,
    required String content,
    int? expectedMtimeMs,
    bool create = false,
    bool createOnly = false,
  }) {
    final body = <String, dynamic>{
      'path': path,
      'content': content,
      'create': create,
      if (createOnly) 'createOnly': true,
      'expectedMtimeMs': ?expectedMtimeMs,
    };
    return _postFileOp(
      address: address,
      endpoint: '/api/files/write',
      body: body,
      fallbackPath: path,
    );
  }

  /// Tạo tệp hoặc thư mục mới trên máy chủ (`POST /api/files/create`)
  @override
  Future<ServerFileOpResult> createServerPath({
    required String address,
    required String path,
    required bool isDirectory,
  }) {
    return _postFileOp(
      address: address,
      endpoint: '/api/files/create',
      body: {
        'path': path,
        'kind': isDirectory ? 'dir' : 'file',
      },
      fallbackPath: path,
    );
  }

  /// Đổi tên hoặc di chuyển tệp/thư mục trên máy chủ (`POST /api/files/rename`)
  @override
  Future<ServerFileOpResult> renameServerPath({
    required String address,
    required String from,
    required String to,
  }) {
    return _postFileOp(
      address: address,
      endpoint: '/api/files/rename',
      body: {
        'from': from,
        'to': to,
      },
      fallbackPath: to,
    );
  }

  /// Xóa tệp hoặc thư mục trên máy chủ (`POST /api/files/delete`)
  @override
  Future<ServerFileOpResult> deleteServerPath({
    required String address,
    required String path,
    bool permanent = false,
  }) {
    return _postFileOp(
      address: address,
      endpoint: '/api/files/delete',
      body: {
        'path': path,
        'permanent': permanent,
      },
      fallbackPath: path,
    );
  }

  /// Đọc một đoạn dòng của tệp văn bản (`/api/files/lines`); không nạp cả tệp
  @override
  Future<ServerFileLinesResponse> fetchServerFileLines({
    required String address,
    required String path,
    required int offset,
    int limit = 200,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/files/lines').replace(
        queryParameters: {
          'path': path,
          'offset': '$offset',
          'limit': '$limit',
        },
      );
      final reply = await httpRequest('GET', uri, timeout: const Duration(seconds: 15));
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      return ServerFileLinesResponse.fromJson(map);
    } catch (e) {
      return ServerFileLinesResponse.failure(path, '$e');
    }
  }

  /// Trạng thái git của project (`/api/git/status`); isRepo = false nếu không phải git repository
  @override
  Future<ServerGitStatus> fetchGitStatus({
    required String address,
    required String projectPath,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/git/status').replace(
        queryParameters: {'projectPath': projectPath},
      );
      final reply = await httpRequest('GET', uri, timeout: const Duration(seconds: 20));
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      return ServerGitStatus.fromJson(map);
    } catch (e) {
      return ServerGitStatus(ok: false, isRepo: false, kinds: const {}, error: '$e');
    }
  }

  /// Stage tất cả thay đổi và tạo Git commit mới (`POST /api/git/commit`)
  @override
  Future<GitCommitCreateResponse> commitGitChanges({
    required String address,
    required String projectPath,
    required String message,
    bool stageAll = true,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/git/commit');
      final reply = await httpRequest(
        'POST',
        uri,
        json: {
          'projectPath': projectPath,
          'message': message,
          'stageAll': stageAll,
        },
        timeout: const Duration(seconds: 30),
      );
      if (reply.text.trim().isEmpty) {
        return GitCommitCreateResponse(
          ok: false,
          message: 'Máy chủ trả về phản hồi rỗng (HTTP ${reply.status})',
          error: 'EmptyResponse',
        );
      }
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      return GitCommitCreateResponse.fromJson(map);
    } catch (e) {
      return GitCommitCreateResponse(
        ok: false,
        message: 'Không thể gửi yêu cầu commit tới máy chủ: $e',
        error: '$e',
      );
    }
  }

  /// Lấy URL trực tiếp để tải hoặc xem tệp / hình ảnh từ Rust Server
  @override
  String getFileDownloadUrl({
    required String address,
    required String remotePath,
  }) {
    final baseUrl = normalizeBaseUrl(address);
    return Uri.parse('$baseUrl/api/files/download')
        .replace(queryParameters: {'path': remotePath})
        .toString();
  }

  /// Tải file của máy server về thiết bị bằng luồng SFTP chung (chuẩn bị rồi tải theo khối, có tiến trình).
  /// File lưu vào Downloads (máy để bàn) hoặc Downloads/Documents trên điện thoại.
  @override
  Future<FileDownloadResult> downloadFileFromServer({
    required String address,
    required String remotePath,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    try {
      final prepared = await _local.run(
        address,
        (sid) => _local.repo.prepareDownload(address, sid, [remotePath]),
      );
      if (!prepared.ok || prepared.downloadId.isEmpty) {
        return FileDownloadResult(
          ok: false,
          savedPath: '',
          sizeBytes: 0,
          error: prepared.error.isNotEmpty
              ? prepared.error
              : 'Không chuẩn bị được file tải xuống',
        );
      }
      final file = await _transfers.fetchToTemp(
        address: address,
        downloadId: prepared.downloadId,
        name: prepared.downloadName,
        expectedSize: prepared.size,
        onProgress: onProgress,
      );
      final savedPath = await saveToDownloads(file);
      return FileDownloadResult(
        ok: true,
        savedPath: savedPath,
        sizeBytes: file.size,
      );
    } catch (e) {
      return FileDownloadResult(
        ok: false,
        savedPath: '',
        sizeBytes: 0,
        error: '$e',
      );
    }
  }

  static const MethodChannel _fileOpenerChannel =
      MethodChannel('vn.muop.agents/file_opener');

  /// Mở tệp đã tải trên thiết bị. Android chuyển APK sang bảng chia sẻ.
  @override
  Future<({bool ok, String error})> openDownloadedFile(String savedPath) async {
    final cleanPath = savedPath.trim();
    if (cleanPath.isEmpty) {
      return (ok: false, error: 'Đường dẫn tệp trống');
    }
    // Trình duyệt không mở được tệp trên máy người dùng bằng đường dẫn
    if (kIsWeb) {
      return (ok: false, error: 'Mở tệp trực tiếp chưa hỗ trợ trên web');
    }
    try {
      // Android: đường dẫn content:// (Downloads qua MediaStore) được native xử lý trực tiếp.
      // iOS: native present UIDocumentInteractionController cho tệp trong Documents.
      if (Platform.isAndroid || Platform.isIOS) {
        await _fileOpenerChannel.invokeMethod<bool>(
          'openFile',
          {'path': cleanPath},
        );
        return (ok: true, error: '');
      }

      final f = File(cleanPath);
      if (!await f.exists()) {
        return (ok: false, error: 'Tệp không tồn tại tại: $cleanPath');
      }

      if (Platform.isLinux) {
        final res = await Process.run('xdg-open', [cleanPath]);
        if (res.exitCode == 0) {
          return (ok: true, error: '');
        }
        return (ok: false, error: '${res.stderr}'.trim());
      } else if (Platform.isMacOS) {
        await Process.run('open', [cleanPath]);
        return (ok: true, error: '');
      } else if (Platform.isWindows) {
        await Process.run('explorer', [cleanPath]);
        return (ok: true, error: '');
      }
      return (ok: false, error: 'Nền tảng chưa hỗ trợ mở tệp trực tiếp');
    } catch (e) {
      return (ok: false, error: '$e');
    }
  }
}
