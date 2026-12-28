
class ServerFileEntry {
  const ServerFileEntry({
    required this.name,
    required this.path,
    required this.isDir,
    required this.size,
    required this.modifiedAt,
    this.permissions = '',
  });

  final String name;
  final String path;
  final bool isDir;
  final int size;
  final DateTime modifiedAt;
  final String permissions;

  String get formattedSize {
    if (isDir) return 'DIR';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '${(size / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  factory ServerFileEntry.fromJson(Map<String, dynamic> json) {
    return ServerFileEntry(
      name: '${json['name'] ?? ''}',
      path: '${json['path'] ?? ''}',
      isDir: json['isDir'] == true,
      size: (json['size'] as num?)?.toInt() ?? 0,
      modifiedAt:
          DateTime.tryParse('${json['modifiedAt'] ?? ''}') ?? DateTime.now(),
      permissions: '${json['permissions'] ?? (json['isDir'] == true ? 'drwxr-xr-x' : '-rw-r--r--')}',
    );
  }
}

/// Một đoạn dòng của file văn bản (`/api/files/lines`), dùng để xem file lớn theo từng phần
class ServerFileLinesResponse {
  const ServerFileLinesResponse({
    required this.ok,
    required this.path,
    required this.name,
    required this.size,
    required this.isBinary,
    required this.totalLines,
    required this.offset,
    required this.lines,
    required this.hasMore,
    required this.gitDiff,
    this.error = '',
  });

  final bool ok;
  final String path;
  final String name;
  final int size;
  final bool isBinary;
  final int totalLines;
  final int offset;
  final List<String> lines;
  final bool hasMore;
  final String gitDiff;
  final String error;

  factory ServerFileLinesResponse.fromJson(Map<String, dynamic> json) {
    final rawLines = json['lines'];
    return ServerFileLinesResponse(
      ok: json['ok'] == true,
      path: '${json['path'] ?? ''}',
      name: '${json['name'] ?? ''}',
      size: (json['size'] as num?)?.toInt() ?? 0,
      isBinary: json['isBinary'] == true,
      totalLines: (json['totalLines'] as num?)?.toInt() ?? 0,
      offset: (json['offset'] as num?)?.toInt() ?? 0,
      lines: rawLines is List ? rawLines.map((e) => '$e').toList() : const [],
      hasMore: json['hasMore'] == true,
      gitDiff: '${json['gitDiff'] ?? ''}',
      error: '${json['error'] ?? ''}',
    );
  }

  factory ServerFileLinesResponse.failure(String path, String error) {
    return ServerFileLinesResponse(
      ok: false,
      path: path,
      name: path.split('/').last,
      size: 0,
      isBinary: false,
      totalLines: 0,
      offset: 0,
      lines: const [],
      hasMore: false,
      gitDiff: '',
      error: error,
    );
  }
}

class ServerFileReadResponse {
  const ServerFileReadResponse({
    required this.ok,
    required this.path,
    required this.name,
    required this.size,
    required this.isBinary,
    this.isImage = false,
    required this.content,
    required this.gitDiff,
    this.error = '',
    this.mtimeMs = 0,
    this.truncated = false,
  });

  final bool ok;
  final String path;
  final String name;
  final int size;
  final bool isBinary;
  final bool isImage;
  final String content;
  final String gitDiff;
  final String error;
  final int mtimeMs;
  final bool truncated;

  bool get isMarkdown {
    final lower = (name.isNotEmpty ? name : path).toLowerCase();
    return lower.endsWith('.md') ||
        lower.endsWith('.markdown') ||
        lower.endsWith('.mdown') ||
        lower.endsWith('.plan');
  }

  bool get isImageFile {
    if (isImage) return true;
    final lower = (name.isNotEmpty ? name : path).toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.ico') ||
        lower.endsWith('.svg');
  }

  factory ServerFileReadResponse.fromJson(Map<String, dynamic> json) {
    return ServerFileReadResponse(
      ok: json['ok'] == true,
      path: '${json['path'] ?? ''}',
      name: '${json['name'] ?? ''}',
      size: (json['size'] as num?)?.toInt() ?? 0,
      isBinary: json['isBinary'] == true,
      isImage: json['isImage'] == true,
      content: '${json['content'] ?? ''}',
      gitDiff: '${json['gitDiff'] ?? ''}',
      error: '${json['error'] ?? ''}',
      mtimeMs: (json['mtimeMs'] as num?)?.toInt() ?? 0,
      truncated: json['truncated'] == true,
    );
  }
}

/// Kết quả dùng chung cho các thao tác ghi/tạo/đổi tên/xóa tệp trên máy chủ
/// (`/api/files/write`, `/api/files/create`, `/api/files/rename`, `/api/files/delete`).
class ServerFileOpResult {
  const ServerFileOpResult({
    required this.ok,
    this.path = '',
    this.error = '',
    this.errorCode = '',
    this.conflict = false,
    this.trashed = false,
    this.size = 0,
    this.mtimeMs = 0,
  });

  final bool ok;
  final String path;
  final String error;
  final String errorCode;
  final bool conflict;
  final bool trashed;
  final int size;
  final int mtimeMs;

  static int _asInt(Object? value) {
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value) ?? 0;
    return 0;
  }

  factory ServerFileOpResult.fromJson(Map<String, dynamic> json) {
    final rawPath = json['path'] ?? json['to'];
    final rawError = json['error'];
    final rawErrorCode = json['errorCode'];
    return ServerFileOpResult(
      ok: json['ok'] == true,
      path: rawPath is String ? rawPath : '',
      error: rawError is String ? rawError : (rawError == null ? '' : '$rawError'),
      errorCode: rawErrorCode is String
          ? rawErrorCode
          : (rawErrorCode == null ? '' : '$rawErrorCode'),
      conflict: json['conflict'] == true,
      trashed: json['trashed'] == true,
      size: _asInt(json['size']),
      mtimeMs: _asInt(json['mtimeMs']),
    );
  }

  factory ServerFileOpResult.networkError({
    String path = '',
    String error = 'Không kết nối được máy chủ',
  }) {
    return ServerFileOpResult(
      ok: false,
      path: path,
      error: error,
      errorCode: 'network',
    );
  }
}

/// Một tệp đang thay đổi trong Git working tree / index (so với HEAD)
class GitFileChange {
  const GitFileChange({
    required this.path,
    required this.relativePath,
    required this.status,
    this.staged = false,
    this.unstaged = true,
    this.addedLines = 0,
    this.removedLines = 0,
    this.isBinary = false,
  });

  final String path;
  final String relativePath;

  /// "created" | "modified" | "deleted" | "renamed"
  final String status;
  final bool staged;
  final bool unstaged;
  final int addedLines;
  final int removedLines;
  final bool isBinary;

  String get basename {
    final parts = relativePath.isNotEmpty
        ? relativePath.split('/')
        : path.split('/');
    return parts.isNotEmpty ? parts.last : path;
  }

  String get actionCode => switch (status) {
        'created' => 'WRITE',
        'deleted' => 'DELETE',
        'renamed' => 'RENAME',
        _ => 'EDIT',
      };

  factory GitFileChange.fromJson(Map<String, dynamic> json) {
    return GitFileChange(
      path: '${json['path'] ?? ''}',
      relativePath: '${json['relativePath'] ?? ''}',
      status: '${json['status'] ?? 'modified'}',
      staged: json['staged'] == true,
      unstaged: json['unstaged'] == true,
      addedLines: (json['addedLines'] as num?)?.toInt() ?? 0,
      removedLines: (json['removedLines'] as num?)?.toInt() ?? 0,
      isBinary: json['isBinary'] == true,
    );
  }
}

/// Trạng thái git của project so với HEAD (`/api/git/status`)
class ServerGitStatus {
  const ServerGitStatus({
    required this.ok,
    required this.isRepo,
    required this.kinds,
    this.repoRoot = '',
    this.branch = '',
    this.changes = const [],
    this.totalAddedLines = 0,
    this.totalRemovedLines = 0,
    this.truncated = false,
    this.error = '',
  });

  final bool ok;
  final bool isRepo;

  /// Đường dẫn tuyệt đối → "created" | "modified" | "deleted"
  final Map<String, String> kinds;
  final String repoRoot;
  final String branch;
  final List<GitFileChange> changes;
  final int totalAddedLines;
  final int totalRemovedLines;
  final bool truncated;
  final String error;

  factory ServerGitStatus.fromJson(Map<String, dynamic> json) {
    final raw = json['kinds'];
    final kinds = <String, String>{};
    if (raw is Map) {
      raw.forEach((k, v) => kinds['$k'] = '$v');
    }
    final changes = <GitFileChange>[];
    if (json['changes'] is List) {
      for (final item in json['changes'] as List) {
        if (item is Map) {
          changes.add(GitFileChange.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return ServerGitStatus(
      ok: json['ok'] == true,
      isRepo: json['isRepo'] == true,
      kinds: kinds,
      repoRoot: '${json['repoRoot'] ?? ''}',
      branch: '${json['branch'] ?? ''}',
      changes: changes,
      totalAddedLines: (json['totalAddedLines'] as num?)?.toInt() ?? 0,
      totalRemovedLines: (json['totalRemovedLines'] as num?)?.toInt() ?? 0,
      truncated: json['truncated'] == true,
      error: '${json['error'] ?? ''}',
    );
  }
}

/// Kết quả tạo Git commit (`POST /api/git/commit`)
class GitCommitCreateResponse {
  const GitCommitCreateResponse({
    required this.ok,
    required this.message,
    this.commitHash = '',
    this.branch = '',
    this.committedFiles = 0,
    this.output = '',
    this.error = '',
  });

  final bool ok;
  final String message;
  final String commitHash;
  final String branch;
  final int committedFiles;
  final String output;
  final String error;

  factory GitCommitCreateResponse.fromJson(Map<String, dynamic> json) {
    return GitCommitCreateResponse(
      ok: json['ok'] == true,
      message: '${json['message'] ?? ''}',
      commitHash: '${json['commitHash'] ?? ''}',
      branch: '${json['branch'] ?? ''}',
      committedFiles: (json['committedFiles'] as num?)?.toInt() ?? 0,
      output: '${json['output'] ?? ''}',
      error: '${json['error'] ?? ''}',
    );
  }
}

class ServerDirListResponse {
  const ServerDirListResponse({
    required this.ok,
    required this.currentPath,
    required this.parentPath,
    required this.entries,
    this.error = '',
  });

  final bool ok;
  final String currentPath;
  final String parentPath;
  final List<ServerFileEntry> entries;
  final String error;

  factory ServerDirListResponse.fromJson(Map<String, dynamic> json) {
    final list = <ServerFileEntry>[];
    if (json['entries'] is List) {
      for (final item in json['entries'] as List) {
        if (item is Map) {
          list.add(ServerFileEntry.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return ServerDirListResponse(
      ok: json['ok'] == true,
      currentPath: '${json['currentPath'] ?? ''}',
      parentPath: '${json['parentPath'] ?? ''}',
      entries: list,
      error: '${json['error'] ?? ''}',
    );
  }
}

class FileDownloadResult {
  const FileDownloadResult({
    required this.ok,
    required this.savedPath,
    required this.sizeBytes,
    this.error = '',
  });

  final bool ok;
  final String savedPath;
  final int sizeBytes;
  final String error;
}
