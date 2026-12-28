import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';

/// Trạng thái thay đổi của một file trong phiên làm việc hiện tại
enum ExplorerChangeStatus { created, modified }

/// Số file mới / đã sửa nằm bên trong một thư mục
class _FolderCounts {
  int created = 0;
  int modified = 0;
}

class _TreeNode {
  _TreeNode(this.entry, this.depth);

  final ServerFileEntry entry;
  final int depth;
  bool expanded = false;
  bool loading = false;
  String? error;
  List<_TreeNode>? children;
}

enum _TreeMenuAction {
  newFile,
  newFolder,
  rename,
  delete,
  copyPath,
  copyRelativePath,
  refresh,
}

enum _BusyKind {
  creating('Đang tạo…'),
  renaming('Đang đổi tên…'),
  deleting('Đang xóa…');

  const _BusyKind(this.label);
  final String label;
}

enum _InlineEditMode { createFile, createFolder, rename }

class _InlineEditState {
  _InlineEditState({
    required this.id,
    required this.mode,
    required this.parentPath,
    required this.depth,
    this.targetPath,
    this.draftText = '',
  });

  final int id;
  final _InlineEditMode mode;
  final String parentPath;
  final int depth;
  final String? targetPath;
  String draftText;
  String? errorText;
  bool submitting = false;

  bool get isCreate =>
      mode == _InlineEditMode.createFile ||
      mode == _InlineEditMode.createFolder;
  bool get isDirectory => mode == _InlineEditMode.createFolder;
}

class _FlatRow {
  const _FlatRow.node(this.node) : createEdit = null;
  const _FlatRow.createInput(this.createEdit) : node = null;

  final _TreeNode? node;
  final _InlineEditState? createEdit;
}

String _normalizePath(String path) {
  if (path.isEmpty || path == '/') return '/';
  var end = path.length;
  while (end > 1 && path[end - 1] == '/') {
    end--;
  }
  return path.substring(0, end);
}

String _parentOf(String path) {
  final norm = _normalizePath(path);
  if (norm == '/') return '/';
  final slash = norm.lastIndexOf('/');
  if (slash <= 0) return '/';
  return norm.substring(0, slash);
}

String _joinPath(String dir, String name) {
  final norm = _normalizePath(dir);
  if (norm == '/') return '/$name';
  return '$norm/$name';
}

String _relativeToRoot(String path, String rootPath) {
  final normPath = _normalizePath(path);
  final normRoot = _normalizePath(rootPath);
  if (normPath == normRoot) return '.';
  if (normRoot == '/') {
    return normPath.startsWith('/') ? normPath.substring(1) : normPath;
  }
  final prefix = '$normRoot/';
  if (normPath.startsWith(prefix)) {
    return normPath.substring(prefix.length);
  }
  return normPath;
}

TextSelection _selectionForRename(String name, bool isDir) {
  if (isDir) {
    return TextSelection(baseOffset: 0, extentOffset: name.length);
  }
  final lastDot = name.lastIndexOf('.');
  if (lastDot > 0) {
    return TextSelection(baseOffset: 0, extentOffset: lastDot);
  }
  return TextSelection(baseOffset: 0, extentOffset: name.length);
}

String _mapOpError(ServerFileOpResult res) {
  switch (res.errorCode.trim().toLowerCase()) {
    case 'exists':
      return 'Tên đã tồn tại';
    case 'not_found':
      return 'Không tìm thấy tệp hoặc thư mục';
    case 'protected':
      return 'Đường dẫn được bảo vệ, không thể thao tác';
    case 'network':
      return 'Không kết nối được máy chủ';
    case 'timeout':
      return 'Quá thời gian phản hồi từ máy chủ';
    case 'permission':
    case 'permission_denied':
    case 'eacces':
      return 'Không có quyền thực hiện thao tác';
    case 'invalid':
    case 'invalid_name':
    case 'invalid_path':
      return 'Tên hoặc đường dẫn không hợp lệ';
    case 'conflict':
      return 'Tệp đã thay đổi trên máy chủ';
    case 'trash_unavailable':
      return 'Không thể chuyển vào thùng rác';
    case 'not_empty':
      return 'Thư mục không trống';
    case 'outside_workspace':
      return 'Đường dẫn nằm ngoài dự án';
    default:
      final msg = res.error.trim();
      return msg.isNotEmpty ? msg : 'Thao tác thất bại';
  }
}

/// Cây thư mục của project trên server. Hỗ trợ tạo tệp/thư mục, đổi tên, xóa,
/// menu ngữ cảnh (chuột phải / giữ lâu) và phím tắt F2 / Delete.
/// File và thư mục có thay đổi được tô màu: mới = xanh (success), đã sửa = vàng (warning).
/// Thư mục hiển thị chữ N (có file mới bên trong, ưu tiên hơn) hoặc M (có file đã sửa).
class ProjectTreeExplorer extends StatefulWidget {
  const ProjectTreeExplorer({
    super.key,
    required this.serverAddress,
    required this.rootPath,
    required this.selectedFilePath,
    required this.onOpenFile,
    this.fileStatuses = const {},
    this.onCollapse,
    this.onPathCreated,
    this.onPathRenamed,
    this.onPathDeleted,
    this.filesRepository,
    this.exploreRepository,
  });

  final String serverAddress;
  final String rootPath;
  final String? selectedFilePath;
  final ValueChanged<String> onOpenFile;

  /// Thay đổi do agent ghi trong conversation (đường dẫn tuyệt đối). Chỉ dùng khi project không phải git repo.
  final Map<String, ExplorerChangeStatus> fileStatuses;
  final VoidCallback? onCollapse;

  /// Callback tùy chọn cho workbench (T6)
  final ValueChanged<String>? onPathCreated;
  final void Function(String from, String to)? onPathRenamed;
  final ValueChanged<String>? onPathDeleted;

  /// Cho phép tiêm repository giả khi kiểm thử
  final ServerFilesRepository? filesRepository;
  final ExploreRepository? exploreRepository;

  @override
  State<ProjectTreeExplorer> createState() => _ProjectTreeExplorerState();
}

class _ProjectTreeExplorerState extends State<ProjectTreeExplorer> {
  static const _opTimeout = Duration(seconds: 20);

  List<_TreeNode> _roots = const [];
  bool _loadingRoot = false;
  String? _rootError;
  bool _showHidden = false;

  /// Các thư mục đang mở, để giữ lại khi làm mới hoặc đổi chế độ hiện file ẩn
  final Set<String> _expandedPaths = {};

  /// Trạng thái theo git (so với HEAD). Chỉ dùng khi project là git repository.
  Map<String, ExplorerChangeStatus> _gitStatuses = {};
  bool _gitLoaded = false;
  bool _isGitRepo = false;
  int _gitRequest = 0;

  /// Thư mục explorer đang đăng ký theo dõi trên server (gốc và các thư mục đang mở)
  final Set<String> _watching = {};
  StreamSubscription<String>? _changedSub;

  /// Dòng đang được chọn/focus để thao tác thanh công cụ & phím tắt (F2 / Delete)
  String? _activePath;
  final FocusNode _treeFocusNode = FocusNode(debugLabel: 'project_tree_focus');

  /// Trạng thái nhập tại chỗ (tạo mới hoặc đổi tên)
  _InlineEditState? _inlineEdit;
  int _nextEditId = 1;

  /// Các đường dẫn đang bận xử lý trên server (để khóa dòng & hiện trạng thái bận)
  final Map<String, _BusyKind> _busyByPath = {};

  /// Lỗi thao tác trên từng dòng (hiện tại chỗ dưới dòng đó, không tự bật hộp thoại)
  final Map<String, String> _rowErrors = {};

  /// Số phiên yêu cầu danh sách theo từng thư mục đã chuẩn hóa, để bỏ phản hồi cũ đến trễ
  final Map<String, int> _folderListSeq = {};
  int _treeEpoch = 0;

  /// Theo dõi vòng đời State để tránh requestFocus sau dispose
  bool _disposed = false;

  int _nextFolderSeq(String normPath) {
    final next = (_folderListSeq[normPath] ?? 0) + 1;
    _folderListSeq[normPath] = next;
    return next;
  }

  bool _isLatestFolderSeq(String normPath, int seq) =>
      _folderListSeq[normPath] == seq;

  void _requestTreeFocusIfAlive() {
    if (!mounted || _disposed || _treeFocusNode.context == null) return;
    _treeFocusNode.requestFocus();
  }

  ServerFilesRepository get _filesRepo =>
      widget.filesRepository ?? AppDependencies.serverFiles;

  ExploreRepository get _exploreRepo =>
      widget.exploreRepository ?? AppDependencies.explore;

  String get _normalizedRoot => _normalizePath(widget.rootPath);

  /// Màu theo git nếu project là repo; không có git thì dựa vào thay đổi do agent ghi
  Map<String, ExplorerChangeStatus> get _statuses =>
      _gitLoaded && _isGitRepo ? _gitStatuses : widget.fileStatuses;

  Duration _animDuration(BuildContext context) => reduceMotionOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 180);

  @override
  void initState() {
    super.initState();
    _changedSub = _exploreRepo.changedRooms.listen(_onRoomChanged);
    _loadRoot();
  }

  @override
  void dispose() {
    _disposed = true;
    _changedSub?.cancel();
    _releaseAllWatches();
    _treeFocusNode.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ProjectTreeExplorer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.exploreRepository != widget.exploreRepository) {
      _changedSub?.cancel();
      _releaseAllWatches(repo: oldWidget.exploreRepository);
      _changedSub = _exploreRepo.changedRooms.listen(_onRoomChanged);
      _syncWatch();
    }
    if (oldWidget.rootPath != widget.rootPath ||
        oldWidget.serverAddress != widget.serverAddress) {
      _treeEpoch++;
      _folderListSeq.clear();
      _releaseAllWatches();
      _expandedPaths.clear();
      _busyByPath.clear();
      _rowErrors.clear();
      _inlineEdit = null;
      _activePath = null;
      _loadRoot();
    } else if (_agentStatusChanged(
      oldWidget.fileStatuses,
      widget.fileStatuses,
    )) {
      // Agent vừa sửa file: cập nhật lại màu theo git
      _loadGitStatus();
    }
  }

  bool _agentStatusChanged(
    Map<String, ExplorerChangeStatus> before,
    Map<String, ExplorerChangeStatus> after,
  ) {
    if (before.length != after.length) return true;
    for (final entry in before.entries) {
      if (after[entry.key] != entry.value) return true;
    }
    return false;
  }

  /// Lấy trạng thái git của project. Bỏ kết quả của yêu cầu cũ nếu đã có yêu cầu mới hơn.
  Future<void> _loadGitStatus() async {
    final request = ++_gitRequest;
    try {
      final res = await _filesRepo.fetchGitStatus(
        address: widget.serverAddress,
        projectPath: widget.rootPath,
      );
      if (!mounted || request != _gitRequest) return;
      final statuses = <String, ExplorerChangeStatus>{};
      if (res.ok && res.isRepo) {
        res.kinds.forEach((path, kind) {
          if (kind == 'created') {
            statuses[path] = ExplorerChangeStatus.created;
          } else if (kind == 'modified') {
            statuses[path] = ExplorerChangeStatus.modified;
          }
        });
      }
      setState(() {
        _gitStatuses = statuses;
        _isGitRepo = res.ok && res.isRepo;
        _gitLoaded = true;
      });
    } catch (_) {
      // Lỗi git status không làm hỏng cây thư mục
    }
  }

  /// Đăng ký theo dõi đúng các thư mục đang hiển thị (gốc và thư mục đang mở); thư mục đã đóng thì bỏ theo dõi
  void _syncWatch() {
    final desired = <String>{
      if (widget.rootPath.isNotEmpty) widget.rootPath,
      ..._expandedPaths,
    };
    for (final path in desired.difference(_watching)) {
      _exploreRepo.watch(path);
    }
    for (final path in _watching.difference(desired)) {
      _exploreRepo.unwatch(path);
    }
    _watching
      ..clear()
      ..addAll(desired);
  }

  void _releaseAllWatches({ExploreRepository? repo}) {
    final target = repo ?? _exploreRepo;
    for (final path in _watching) {
      target.unwatch(path);
    }
    _watching.clear();
  }

  /// Server báo một thư mục đang xem đã đổi: nạp lại đúng thư mục đó, giữ nguyên các thư mục con đang mở
  void _onRoomChanged(String room) {
    if (!mounted) return;
    final changed = _watching
        .where((path) => _exploreRepo.roomOf(path) == room)
        .toList();
    if (changed.isEmpty) return;
    for (final path in changed) {
      _refreshFolder(path);
    }
    _loadGitStatus();
  }

  /// Đối soát một thư mục trực tiếp qua `GET /api/files/list` (không chỉ dựa vào socket).
  Future<void> _reconcileFolder(String path, {bool showLoading = false}) async {
    final normPath = _normalizePath(path);
    final isRoot = normPath == _normalizedRoot;
    final node = isRoot ? null : _findNode(_roots, normPath);
    if (!isRoot && node == null) return;

    final epoch = _treeEpoch;
    final seq = _nextFolderSeq(normPath);
    if (showLoading && mounted) {
      setState(() {
        if (isRoot) {
          _loadingRoot = true;
          _rootError = null;
        } else {
          node!.loading = true;
          node.error = null;
        }
      });
    }
    try {
      final fresh = isRoot
          ? await _fetchChildren(widget.rootPath, 0)
          : await _fetchChildren(node!.entry.path, node.depth + 1);
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      if (isRoot) {
        setState(() {
          _roots = _mergeNodes(_roots, fresh);
          _loadingRoot = false;
          _rootError = null;
        });
        return;
      }
      final current = _findNode(_roots, normPath);
      if (current == null) return;
      setState(() {
        current.children = _mergeNodes(current.children ?? const [], fresh);
        current.error = null;
        current.loading = false;
      });
    } catch (e) {
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      final detail = '$e'.trim();
      final msg = detail.isEmpty ? 'Không tải được thư mục' : detail;
      if (isRoot) {
        setState(() {
          _loadingRoot = false;
          _rootError = msg;
        });
        return;
      }
      final current = _findNode(_roots, normPath);
      if (current == null) return;
      setState(() {
        current.loading = false;
        current.error = msg;
      });
    }
  }

  Future<void> _refreshFolder(String path) async {
    final normPath = _normalizePath(path);
    final isRoot = normPath == _normalizedRoot;
    final node = isRoot ? null : _findNode(_roots, normPath);
    if (!isRoot && (node == null || !node.expanded || node.loading)) return;

    final epoch = _treeEpoch;
    final seq = _nextFolderSeq(normPath);
    try {
      final fresh = isRoot
          ? await _fetchChildren(widget.rootPath, 0)
          : await _fetchChildren(node!.entry.path, node.depth + 1);
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      if (isRoot) {
        setState(() {
          _roots = _mergeNodes(_roots, fresh);
          _rootError = null;
        });
        return;
      }
      final current = _findNode(_roots, normPath);
      if (current == null) return;
      setState(() {
        current.children = _mergeNodes(current.children ?? const [], fresh);
        current.error = null;
      });
    } catch (e) {
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      final detail = '$e'.trim();
      final msg = detail.isEmpty ? 'Không tải được thư mục' : detail;
      if (isRoot) {
        setState(() => _rootError = msg);
        return;
      }
      final current = _findNode(_roots, normPath);
      if (current == null) return;
      setState(() => current.error = msg);
    }
  }

  void _retryFolder(_TreeNode node) {
    if (node.children == null || !node.expanded) {
      _expand(node);
    } else {
      _reconcileFolder(node.entry.path, showLoading: true);
    }
  }

  /// Giữ trạng thái mở và các con đã tải của những thư mục vẫn còn
  List<_TreeNode> _mergeNodes(List<_TreeNode> old, List<_TreeNode> fresh) {
    final byPath = {for (final n in old) _normalizePath(n.entry.path): n};
    for (final node in fresh) {
      final before = byPath[_normalizePath(node.entry.path)];
      if (before != null && before.entry.isDir) {
        node.expanded = before.expanded;
        node.children = before.children;
        node.error = before.error;
        node.loading = before.loading;
      }
    }
    return fresh;
  }

  _TreeNode? _findNode(List<_TreeNode> nodes, String path) {
    final norm = _normalizePath(path);
    for (final node in nodes) {
      if (_normalizePath(node.entry.path) == norm) return node;
      final children = node.children;
      if (children != null) {
        final found = _findNode(children, norm);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Lấy danh sách con của một thư mục, sắp thư mục trước rồi theo tên
  Future<List<_TreeNode>> _fetchChildren(String path, int depth) async {
    final res = await _filesRepo.fetchServerDirectory(
      address: widget.serverAddress,
      path: path,
      showHidden: _showHidden,
    );
    if (!res.ok) {
      throw res.error.isEmpty ? 'Không đọc được thư mục' : res.error;
    }
    final entries =
        res.entries.where((e) {
          // Chỉ ẩn file/thư mục có dấu chấm ở đầu tên, trừ khi bật hiện file ẩn
          return _showHidden || !e.name.startsWith('.');
        }).toList()..sort((a, b) {
          if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
    return entries.map((e) => _TreeNode(e, depth)).toList();
  }

  Future<void> _loadRoot() async {
    final normRoot = _normalizedRoot;
    final epoch = _treeEpoch;
    final seq = _nextFolderSeq(normRoot);
    _loadGitStatus();
    _syncWatch();
    setState(() {
      _loadingRoot = true;
      _rootError = null;
    });
    try {
      final nodes = await _fetchChildren(widget.rootPath, 0);
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normRoot, seq)) {
        return;
      }
      setState(() {
        _roots = nodes;
        _loadingRoot = false;
        _rootError = null;
      });
      await _restoreExpanded(_roots);
    } catch (e) {
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normRoot, seq)) {
        return;
      }
      final detail = '$e'.trim();
      setState(() {
        _roots = const [];
        _loadingRoot = false;
        _rootError = detail.isEmpty ? 'Không tải được thư mục' : detail;
      });
    }
  }

  /// Mở lại các thư mục đã mở trước đó (sau khi làm mới hoặc đổi chế độ file ẩn)
  Future<void> _restoreExpanded(List<_TreeNode> nodes) async {
    for (final node in nodes) {
      if (node.entry.isDir && _expandedPaths.contains(node.entry.path)) {
        await _expand(node);
      }
    }
  }

  Future<void> _expand(_TreeNode node) async {
    if (!mounted) return;
    final normPath = _normalizePath(node.entry.path);
    final epoch = _treeEpoch;
    final seq = _nextFolderSeq(normPath);
    setState(() {
      node.expanded = true;
      node.loading = true;
      node.error = null;
    });
    _expandedPaths.add(node.entry.path);
    _syncWatch();
    try {
      final children = await _fetchChildren(node.entry.path, node.depth + 1);
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      final current = _findNode(_roots, normPath) ?? node;
      setState(() {
        current.children = _mergeNodes(current.children ?? const [], children);
        current.loading = false;
        current.error = null;
      });
      await _restoreExpanded(current.children!);
    } catch (e) {
      if (!mounted || epoch != _treeEpoch || !_isLatestFolderSeq(normPath, seq)) {
        return;
      }
      final current = _findNode(_roots, normPath) ?? node;
      final detail = '$e'.trim();
      setState(() {
        current.loading = false;
        current.error = detail.isEmpty ? 'Không tải được thư mục' : detail;
      });
    }
  }

  Future<void> _toggle(_TreeNode node) async {
    final path = node.entry.path;
    if (_isPathBusy(path)) return;
    setState(() => _activePath = path);
    _requestTreeFocusIfAlive();

    if (!node.entry.isDir) {
      widget.onOpenFile(path);
      return;
    }
    if (node.expanded) {
      setState(() {
        node.expanded = false;
        _expandedPaths.remove(path);
      });
      _syncWatch();
      return;
    }
    if (node.children != null) {
      setState(() {
        node.expanded = true;
        _expandedPaths.add(path);
      });
      _syncWatch();
      return;
    }
    await _expand(node);
  }

  void _collapseAll() {
    void collapse(List<_TreeNode> nodes) {
      for (final node in nodes) {
        if (node.entry.isDir) {
          node.expanded = false;
          final children = node.children;
          if (children != null) collapse(children);
        }
      }
    }

    setState(() {
      collapse(_roots);
      _expandedPaths.clear();
      if (_inlineEdit != null && !_inlineEdit!.submitting) {
        _inlineEdit = null;
      }
    });
    _syncWatch();
  }

  void _toggleHidden() {
    setState(() => _showHidden = !_showHidden);
    _loadRoot();
  }

  bool _isPathBusy(String path) => _busyByPath.containsKey(_normalizePath(path));

  /// Xác định thư mục đích cho thao tác "Tệp mới" / "Thư mục mới" từ thanh công cụ
  String _resolveToolbarTargetDir() {
    final candidate = _activePath ?? widget.selectedFilePath;
    if (candidate == null || candidate.trim().isEmpty) {
      return _normalizedRoot;
    }
    final node = _findNode(_roots, candidate);
    if (node != null) {
      return node.entry.isDir
          ? _normalizePath(node.entry.path)
          : _parentOf(node.entry.path);
    }
    final parent = _parentOf(candidate);
    if (parent == _normalizedRoot || parent.startsWith('$_normalizedRoot/')) {
      return parent;
    }
    return _normalizedRoot;
  }

  /// Các anh em trực tiếp trong [parentPath] để kiểm tra trùng tên
  List<_TreeNode> _siblingsIn(String parentPath) {
    final norm = _normalizePath(parentPath);
    if (norm == _normalizedRoot) return _roots;
    return _findNode(_roots, norm)?.children ?? const [];
  }

  String? _validateName(String raw, _InlineEditState edit) {
    if (raw.trim().isEmpty) return 'Tên không được để trống';
    if (raw != raw.trim()) {
      return 'Tên không được bắt đầu hoặc kết thúc bằng khoảng trắng';
    }
    if (raw == '.' || raw == '..') return 'Tên không hợp lệ';
    if (raw.contains('/') || raw.contains('\\')) {
      return 'Tên không được chứa /';
    }
    final exclude = edit.targetPath == null
        ? null
        : _normalizePath(edit.targetPath!);
    for (final sibling in _siblingsIn(edit.parentPath)) {
      if (exclude != null && _normalizePath(sibling.entry.path) == exclude) {
        continue;
      }
      if (sibling.entry.name == raw) {
        return 'Tên đã tồn tại';
      }
    }
    return null;
  }

  Future<void> _startCreate({
    required bool isDirectory,
    String? targetDir,
  }) async {
    if (_inlineEdit?.submitting == true) return;
    final dir = _normalizePath(targetDir ?? _resolveToolbarTargetDir());
    var depth = 0;

    if (dir != _normalizedRoot) {
      final parentNode = _findNode(_roots, dir);
      if (parentNode == null) return;
      depth = parentNode.depth + 1;
      if (!parentNode.expanded || parentNode.children == null) {
        if (parentNode.children != null) {
          setState(() {
            parentNode.expanded = true;
            _expandedPaths.add(parentNode.entry.path);
          });
          _syncWatch();
        } else {
          await _expand(parentNode);
          if (!mounted) return;
        }
      }
    }

    setState(() {
      _inlineEdit = _InlineEditState(
        id: _nextEditId++,
        mode: isDirectory
            ? _InlineEditMode.createFolder
            : _InlineEditMode.createFile,
        parentPath: dir,
        depth: depth,
      );
    });
  }

  void _startRename(_TreeNode node) {
    if (_isPathBusy(node.entry.path) || _inlineEdit?.submitting == true) return;
    final path = node.entry.path;
    final norm = _normalizePath(path);
    setState(() {
      _activePath = path;
      _rowErrors.remove(norm);
      _inlineEdit = _InlineEditState(
        id: _nextEditId++,
        mode: _InlineEditMode.rename,
        parentPath: _parentOf(path),
        targetPath: path,
        depth: node.depth,
        draftText: node.entry.name,
      );
    });
  }

  void _cancelInlineEdit() {
    final edit = _inlineEdit;
    if (edit == null || edit.submitting) return;
    setState(() => _inlineEdit = null);
    _requestTreeFocusIfAlive();
  }

  void _onInlineTextChanged(String value) {
    final edit = _inlineEdit;
    if (edit == null || edit.submitting) return;
    edit.draftText = value;
    if (edit.errorText != null) {
      final nextErr = _validateName(value, edit);
      setState(() => edit.errorText = nextErr);
    }
  }

  Future<void> _submitInlineEdit(String rawValue) async {
    final edit = _inlineEdit;
    if (edit == null || edit.submitting) return;
    edit.draftText = rawValue;

    if (edit.mode == _InlineEditMode.rename) {
      final targetPath = edit.targetPath!;
      final node = _findNode(_roots, targetPath);
      if (node != null && rawValue == node.entry.name) {
        setState(() => _inlineEdit = null);
        _requestTreeFocusIfAlive();
        return;
      }
    }

    final validationError = _validateName(rawValue, edit);
    if (validationError != null) {
      setState(() => edit.errorText = validationError);
      return;
    }

    if (edit.isCreate) {
      await _performCreate(edit, rawValue);
    } else {
      await _performRename(edit, rawValue);
    }
  }

  Future<void> _performCreate(_InlineEditState edit, String name) async {
    final targetPath = _joinPath(edit.parentPath, name);
    setState(() {
      edit.submitting = true;
      edit.errorText = null;
    });

    ServerFileOpResult res;
    try {
      res = await _filesRepo
          .createServerPath(
            address: widget.serverAddress,
            path: targetPath,
            isDirectory: edit.isDirectory,
          )
          .timeout(_opTimeout);
    } on TimeoutException {
      res = const ServerFileOpResult(
        ok: false,
        errorCode: 'timeout',
        error: 'Quá thời gian phản hồi từ máy chủ',
      );
    } catch (e) {
      res = ServerFileOpResult(
        ok: false,
        errorCode: 'network',
        error: '$e',
      );
    }

    if (!mounted) return;
    if (res.ok) {
      final createdPath = res.path.trim().isNotEmpty ? res.path : targetPath;
      setState(() {
        _inlineEdit = null;
        _activePath = createdPath;
      });
      await _reconcileFolder(edit.parentPath);
      if (!mounted) return;
      _loadGitStatus();
      widget.onPathCreated?.call(createdPath);
      if (!edit.isDirectory) {
        widget.onOpenFile(createdPath);
      }
      _requestTreeFocusIfAlive();
    } else {
      final msg = _mapOpError(res);
      setState(() {
        edit.submitting = false;
        edit.errorText = msg;
      });
      await _reconcileFolder(edit.parentPath);
    }
  }

  Future<void> _performRename(_InlineEditState edit, String newName) async {
    final fromPath = edit.targetPath!;
    final normFrom = _normalizePath(fromPath);
    final toPath = _joinPath(edit.parentPath, newName);
    final capturedOnRenamed = widget.onPathRenamed;

    setState(() {
      _inlineEdit = null;
      _rowErrors.remove(normFrom);
      _busyByPath[normFrom] = _BusyKind.renaming;
    });

    ServerFileOpResult res;
    try {
      res = await _filesRepo
          .renameServerPath(
            address: widget.serverAddress,
            from: fromPath,
            to: toPath,
          )
          .timeout(_opTimeout);
    } on TimeoutException {
      res = const ServerFileOpResult(
        ok: false,
        errorCode: 'timeout',
        error: 'Quá thời gian phản hồi từ máy chủ',
      );
    } catch (e) {
      res = ServerFileOpResult(
        ok: false,
        errorCode: 'network',
        error: '$e',
      );
    }

    if (res.ok) {
      final finalPath = res.path.trim().isNotEmpty ? res.path : toPath;
      if (mounted) {
        setState(() {
          _busyByPath.remove(normFrom);
          _remapExpandedPaths(fromPath, finalPath);
          _activePath = _remapSinglePath(_activePath, fromPath, finalPath);
        });
        _syncWatch();
      }
      final onRenamed = mounted ? widget.onPathRenamed : capturedOnRenamed;
      onRenamed?.call(fromPath, finalPath);
      if (!mounted) return;
      await _reconcileFolder(edit.parentPath);
      if (!mounted) return;
      _loadGitStatus();
      _requestTreeFocusIfAlive();
    } else {
      if (!mounted) return;
      final msg = _mapOpError(res);
      setState(() {
        _busyByPath.remove(normFrom);
        _rowErrors[normFrom] = msg;
      });
      _requestTreeFocusIfAlive();
      await _reconcileFolder(edit.parentPath);
    }
  }

  void _remapExpandedPaths(String from, String to) {
    final normFrom = _normalizePath(from);
    final normTo = _normalizePath(to);
    final updated = <String>{};
    for (final p in _expandedPaths) {
      final normP = _normalizePath(p);
      if (normP == normFrom) {
        updated.add(normTo);
      } else if (normP.startsWith('$normFrom/')) {
        updated.add('$normTo${normP.substring(normFrom.length)}');
      } else {
        updated.add(p);
      }
    }
    _expandedPaths
      ..clear()
      ..addAll(updated);
  }

  String? _remapSinglePath(String? value, String from, String to) {
    if (value == null) return null;
    final normVal = _normalizePath(value);
    final normFrom = _normalizePath(from);
    final normTo = _normalizePath(to);
    if (normVal == normFrom) return normTo;
    if (normVal.startsWith('$normFrom/')) {
      return '$normTo${normVal.substring(normFrom.length)}';
    }
    return value;
  }

  Future<bool?> _confirmTrashDelete(_TreeNode node) {
    final isDir = node.entry.isDir;
    final name = node.entry.name;
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isDir ? 'Xóa thư mục?' : 'Xóa tệp?'),
        content: Text(
          isDir
              ? 'Chuyển thư mục "$name" (gồm toàn bộ nội dung) vào thùng rác?'
              : 'Chuyển "$name" vào thùng rác?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Chuyển vào thùng rác'),
          ),
        ],
      ),
    );
  }

  Future<bool?> _confirmPermanentDelete(_TreeNode node) {
    final isDir = node.entry.isDir;
    final name = node.entry.name;
    return showDialog<bool>(
      context: context,
      builder: (ctx) {
        final scheme = ctx.scheme;
        return AlertDialog(
          title: const Text('Không thể chuyển vào thùng rác'),
          content: Text(
            isDir
                ? 'Không hỗ trợ thùng rác cho thư mục "$name" (gồm toàn bộ nội dung). Bạn có muốn xóa vĩnh viễn không?'
                : 'Không hỗ trợ thùng rác cho "$name". Bạn có muốn xóa vĩnh viễn không?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Hủy'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: scheme.error,
                foregroundColor: scheme.onError,
              ),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Xóa vĩnh viễn'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _requestDelete(_TreeNode node) async {
    final path = node.entry.path;
    if (_isPathBusy(path)) return;
    setState(() => _activePath = path);

    final confirmed = await _confirmTrashDelete(node);
    if (!mounted || confirmed != true) return;

    await _executeDelete(node, permanent: false);
  }

  Future<void> _executeDelete(_TreeNode node, {required bool permanent}) async {
    final path = node.entry.path;
    final normPath = _normalizePath(path);
    final parentPath = _parentOf(path);
    final capturedOnDeleted = widget.onPathDeleted;

    setState(() {
      _rowErrors.remove(normPath);
      _busyByPath[normPath] = _BusyKind.deleting;
    });

    ServerFileOpResult res;
    try {
      res = await _filesRepo
          .deleteServerPath(
            address: widget.serverAddress,
            path: path,
            permanent: permanent,
          )
          .timeout(_opTimeout);
    } on TimeoutException {
      res = const ServerFileOpResult(
        ok: false,
        errorCode: 'timeout',
        error: 'Quá thời gian phản hồi từ máy chủ',
      );
    } catch (e) {
      res = ServerFileOpResult(
        ok: false,
        errorCode: 'network',
        error: '$e',
      );
    }

    if (res.ok) {
      if (mounted) {
        setState(() {
          _busyByPath.remove(normPath);
          _expandedPaths.removeWhere((p) {
            final np = _normalizePath(p);
            return np == normPath || np.startsWith('$normPath/');
          });
          if (_activePath != null) {
            final na = _normalizePath(_activePath!);
            if (na == normPath || na.startsWith('$normPath/')) {
              _activePath = null;
            }
          }
        });
        _syncWatch();
      }
      final onDeleted = mounted ? widget.onPathDeleted : capturedOnDeleted;
      onDeleted?.call(path);
      if (!mounted) return;
      await _reconcileFolder(parentPath);
      if (!mounted) return;
      _loadGitStatus();
      _requestTreeFocusIfAlive();
      return;
    }

    if (!mounted) return;

    if (!permanent && res.errorCode.trim().toLowerCase() == 'trash_unavailable') {
      setState(() => _busyByPath.remove(normPath));
      final permConfirmed = await _confirmPermanentDelete(node);
      if (!mounted) return;
      if (permConfirmed != true) {
        _requestTreeFocusIfAlive();
        return;
      }
      await _executeDelete(node, permanent: true);
      return;
    }

    final msg = _mapOpError(res);
    setState(() {
      _busyByPath.remove(normPath);
      _rowErrors[normPath] = msg;
    });
    _requestTreeFocusIfAlive();
    await _reconcileFolder(parentPath);
  }

  Future<void> _showNodeContextMenu(_TreeNode node, Offset globalPosition) async {
    if (_isPathBusy(node.entry.path)) return;
    setState(() => _activePath = node.entry.path);
    final overlay =
        Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    if (overlay == null) return;

    final action = await showMenu<_TreeMenuAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(
          value: _TreeMenuAction.newFile,
          child: _MenuItemLabel(
            icon: Icons.note_add_outlined,
            label: 'Tệp mới',
          ),
        ),
        PopupMenuItem(
          value: _TreeMenuAction.newFolder,
          child: _MenuItemLabel(
            icon: Icons.create_new_folder_outlined,
            label: 'Thư mục mới',
          ),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: _TreeMenuAction.rename,
          child: _MenuItemLabel(
            icon: Icons.drive_file_rename_outline_rounded,
            label: 'Đổi tên',
          ),
        ),
        PopupMenuItem(
          value: _TreeMenuAction.delete,
          child: _MenuItemLabel(
            icon: Icons.delete_outline_rounded,
            label: 'Xóa',
            destructive: true,
          ),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: _TreeMenuAction.copyPath,
          child: _MenuItemLabel(
            icon: Icons.content_copy_rounded,
            label: 'Sao chép đường dẫn',
          ),
        ),
        PopupMenuItem(
          value: _TreeMenuAction.copyRelativePath,
          child: _MenuItemLabel(
            icon: Icons.file_copy_outlined,
            label: 'Sao chép đường dẫn tương đối',
          ),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: _TreeMenuAction.refresh,
          child: _MenuItemLabel(
            icon: Icons.refresh_rounded,
            label: 'Làm mới',
          ),
        ),
      ],
    );

    if (!mounted || action == null) return;
    final targetDir = node.entry.isDir
        ? node.entry.path
        : _parentOf(node.entry.path);
    switch (action) {
      case _TreeMenuAction.newFile:
        await _startCreate(isDirectory: false, targetDir: targetDir);
      case _TreeMenuAction.newFolder:
        await _startCreate(isDirectory: true, targetDir: targetDir);
      case _TreeMenuAction.rename:
        _startRename(node);
      case _TreeMenuAction.delete:
        await _requestDelete(node);
      case _TreeMenuAction.copyPath:
        await Clipboard.setData(ClipboardData(text: node.entry.path));
      case _TreeMenuAction.copyRelativePath:
        await Clipboard.setData(
          ClipboardData(
            text: _relativeToRoot(node.entry.path, widget.rootPath),
          ),
        );
      case _TreeMenuAction.refresh:
        await _reconcileFolder(targetDir);
        _loadGitStatus();
    }
  }

  Future<void> _showRootContextMenu(Offset globalPosition) async {
    final overlay =
        Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final action = await showMenu<_TreeMenuAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: const [
        PopupMenuItem(
          value: _TreeMenuAction.newFile,
          child: _MenuItemLabel(
            icon: Icons.note_add_outlined,
            label: 'Tệp mới',
          ),
        ),
        PopupMenuItem(
          value: _TreeMenuAction.newFolder,
          child: _MenuItemLabel(
            icon: Icons.create_new_folder_outlined,
            label: 'Thư mục mới',
          ),
        ),
        PopupMenuDivider(),
        PopupMenuItem(
          value: _TreeMenuAction.refresh,
          child: _MenuItemLabel(
            icon: Icons.refresh_rounded,
            label: 'Làm mới',
          ),
        ),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _TreeMenuAction.newFile:
        await _startCreate(isDirectory: false, targetDir: _normalizedRoot);
      case _TreeMenuAction.newFolder:
        await _startCreate(isDirectory: true, targetDir: _normalizedRoot);
      case _TreeMenuAction.refresh:
        await _loadRoot();
      default:
        break;
    }
  }

  KeyEventResult _handleTreeKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (_inlineEdit != null) return KeyEventResult.ignored;
    final active = _activePath ?? widget.selectedFilePath;
    if (active == null) return KeyEventResult.ignored;
    final target = _findNode(_roots, active);
    if (target == null || _isPathBusy(target.entry.path)) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.f2) {
      _startRename(target);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.delete) {
      _requestDelete(target);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Đếm số file mới / đã sửa bên trong mỗi thư mục nằm trong project
  Map<String, _FolderCounts> _folderCounts() {
    final counts = <String, _FolderCounts>{};
    final root = widget.rootPath.endsWith('/')
        ? widget.rootPath.substring(0, widget.rootPath.length - 1)
        : widget.rootPath;
    _statuses.forEach((filePath, status) {
      if (!filePath.startsWith('$root/')) return;
      var dir = filePath.substring(0, filePath.lastIndexOf('/'));
      while (dir.length > root.length && dir.startsWith(root)) {
        final c = counts.putIfAbsent(dir, _FolderCounts.new);
        if (status == ExplorerChangeStatus.created) {
          c.created++;
        } else {
          c.modified++;
        }
        final slash = dir.lastIndexOf('/');
        if (slash <= 0) break;
        dir = dir.substring(0, slash);
      }
    });
    return counts;
  }

  /// Duỗi cây thành danh sách dòng hiển thị (bao gồm dòng nhập tạo mới nếu có)
  List<_FlatRow> _visibleRows() {
    final rows = <_FlatRow>[];
    final createEdit = (_inlineEdit != null && _inlineEdit!.isCreate)
        ? _inlineEdit
        : null;

    if (createEdit != null && createEdit.parentPath == _normalizedRoot) {
      rows.add(_FlatRow.createInput(createEdit));
    }

    void walk(List<_TreeNode> nodes) {
      for (final node in nodes) {
        rows.add(_FlatRow.node(node));
        if (node.entry.isDir && node.expanded) {
          if (createEdit != null &&
              createEdit.parentPath == _normalizePath(node.entry.path)) {
            rows.add(_FlatRow.createInput(createEdit));
          }
          final children = node.children;
          if (children != null) {
            walk(children);
          }
        }
      }
    }

    walk(_roots);
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final rootName =
        widget.rootPath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '/';
    final disableCreate = _loadingRoot && _roots.isEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 36,
          padding: const EdgeInsets.only(left: 12, right: 4),
          child: Row(
            children: [
              Icon(
                Icons.folder_open_rounded,
                size: 16,
                color: scheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: widget.rootPath,
                  child: Text(
                    rootName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: _showHidden ? 'Ẩn file ẩn (.*)' : 'Hiện file ẩn (.*)',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints.tightFor(
                  width: 28,
                  height: 28,
                ),
                padding: EdgeInsets.zero,
                icon: Icon(
                  _showHidden
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_outlined,
                  size: 16,
                ),
                onPressed: _loadingRoot ? null : _toggleHidden,
              ),
              if (widget.onCollapse != null)
                IconButton(
                  tooltip: 'Thu gọn explorer',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 28,
                    height: 28,
                  ),
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.chevron_left_rounded, size: 18),
                  onPressed: widget.onCollapse,
                ),
            ],
          ),
        ),
        Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: scheme.outlineVariant.withAlpha(110)),
            ),
          ),
          child: Row(
            children: [
              _ToolbarIconButton(
                tooltip: 'Tệp mới',
                icon: Icons.note_add_outlined,
                onPressed: disableCreate
                    ? null
                    : () => _startCreate(isDirectory: false),
              ),
              _ToolbarIconButton(
                tooltip: 'Thư mục mới',
                icon: Icons.create_new_folder_outlined,
                onPressed: disableCreate
                    ? null
                    : () => _startCreate(isDirectory: true),
              ),
              _ToolbarIconButton(
                tooltip: 'Làm mới',
                icon: Icons.refresh_rounded,
                onPressed: _loadingRoot ? null : _loadRoot,
              ),
              _ToolbarIconButton(
                tooltip: 'Thu gọn tất cả',
                icon: Icons.unfold_less_rounded,
                onPressed: _expandedPaths.isEmpty ? null : _collapseAll,
              ),
            ],
          ),
        ),
        Divider(height: 1, color: scheme.outlineVariant),
        Expanded(
          child: Focus(
            focusNode: _treeFocusNode,
            onKeyEvent: _handleTreeKeyEvent,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onSecondaryTapDown: (d) => _showRootContextMenu(d.globalPosition),
              child: _buildBody(context),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final animDur = _animDuration(context);

    if (_loadingRoot && _roots.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ThrottledSpinner(size: 32, strokeWidth: 2),
            const SizedBox(height: 10),
            Text(
              'Đang tải thư mục…',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }
    if (_rootError != null && _roots.isEmpty) {
      final detail = _rootError!;
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              detail == 'Không tải được thư mục'
                  ? detail
                  : 'Không tải được thư mục:\n$detail',
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: _loadingRoot ? null : _loadRoot,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              ),
              child: const Text('Thử lại'),
            ),
          ],
        ),
      );
    }
    final rows = _visibleRows();
    if (rows.isEmpty) {
      return Center(
        child: Text(
          'Thư mục trống',
          style: textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }
    final counts = _folderCounts();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedSize(
          duration: animDur,
          alignment: Alignment.topCenter,
          child: _rootError != null
              ? Container(
                  key: const ValueKey('tree-root-error-banner'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.error.withAlpha(20),
                    border: Border(
                      bottom: BorderSide(color: scheme.error.withAlpha(60)),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 14,
                        color: scheme.error,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _rootError == 'Không tải được thư mục'
                              ? 'Không tải được thư mục'
                              : 'Không tải được thư mục: ${_rootError!}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.error,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _loadingRoot
                            ? null
                            : () => _reconcileFolder(
                                widget.rootPath,
                                showLoading: true,
                              ),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: const Size(0, 26),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          foregroundColor: scheme.error,
                        ),
                        child: const Text('Thử lại'),
                      ),
                    ],
                  ),
                )
              : (_loadingRoot
                    ? Padding(
                        key: const ValueKey('tree-root-reloading'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        child: Row(
                          children: [
                            const ThrottledSpinner(size: 11, strokeWidth: 1.5),
                            const SizedBox(width: 6),
                            Text(
                              'Đang tải thư mục…',
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      )
                    : const SizedBox.shrink()),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 4),
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final row = rows[index];
              final edit = row.createEdit;
              if (edit != null) {
                return _buildCreateInputRow(context, edit);
              }
              return _buildRow(context, row.node!, counts);
            },
          ),
        ),
      ],
    );
  }

  Widget _buildCreateInputRow(BuildContext context, _InlineEditState edit) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final indent = 8.0 + edit.depth * 14.0 + 18.0;
    final animDur = _animDuration(context);

    return AnimatedSize(
      key: ValueKey('tree-create:${edit.parentPath}:${edit.id}'),
      duration: animDur,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: animDur,
        child: edit.submitting
            ? Container(
                key: ValueKey('create-busy:${edit.id}'),
                constraints: const BoxConstraints(minHeight: 28),
                padding: EdgeInsets.only(left: indent, right: 8, top: 3, bottom: 3),
                child: Row(
                  children: [
                    Icon(
                      edit.isDirectory
                          ? Icons.folder_rounded
                          : Icons.insert_drive_file_outlined,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 6),
                    const ThrottledSpinner(size: 12, strokeWidth: 1.6),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _BusyKind.creating.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : _InlineNameInputRow(
                key: ValueKey('create-input:${edit.id}'),
                indent: indent,
                isDirectory: edit.isDirectory,
                initialText: edit.draftText,
                selectStem: false,
                errorText: edit.errorText,
                onChanged: _onInlineTextChanged,
                onSubmit: _submitInlineEdit,
                onCancel: _cancelInlineEdit,
              ),
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    _TreeNode node,
    Map<String, _FolderCounts> counts,
  ) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final path = node.entry.path;
    final normPath = _normalizePath(path);
    final isSelected = !node.entry.isDir && path == widget.selectedFilePath;
    final isActive =
        _activePath != null && _normalizePath(_activePath!) == normPath;
    final indent = 8.0 + node.depth * 14.0;
    final busyKind = _busyByPath[normPath];
    final isBusy = busyKind != null;
    final rowError = _rowErrors[normPath];
    final isRenaming =
        _inlineEdit != null &&
        _inlineEdit!.mode == _InlineEditMode.rename &&
        _inlineEdit!.targetPath != null &&
        _normalizePath(_inlineEdit!.targetPath!) == normPath;
    final animDur = _animDuration(context);

    // Màu và nhãn theo trạng thái thay đổi
    Color? changeColor;
    String? badge;
    String? badgeTooltip;
    if (node.entry.isDir) {
      final c = counts[path];
      // Ưu tiên file đã sửa (M) hơn file mới (N) khi cả hai cùng nằm bên trong
      if (c != null && c.modified > 0) {
        changeColor = context.status.warning;
        badge = 'M';
        badgeTooltip = '${c.modified} file đã sửa bên trong';
      } else if (c != null && c.created > 0) {
        changeColor = context.status.success;
        badge = 'N';
        badgeTooltip = '${c.created} file mới bên trong';
      }
    } else {
      final status = _statuses[path];
      if (status == ExplorerChangeStatus.created) {
        changeColor = context.status.success;
      } else if (status == ExplorerChangeStatus.modified) {
        changeColor = context.status.warning;
      }
    }

    final IconData icon;
    final Color iconColor;
    if (node.entry.isDir) {
      icon = node.expanded ? Icons.folder_open_rounded : Icons.folder_rounded;
      iconColor = changeColor ?? scheme.primary;
    } else {
      icon = Icons.insert_drive_file_outlined;
      iconColor = changeColor ?? scheme.onSurfaceVariant;
    }

    final nameColor = (node.error != null || rowError != null)
        ? scheme.error
        : (changeColor ?? scheme.onSurface);

    final bgColor = isSelected
        ? scheme.primary.withAlpha(28)
        : (isActive ? scheme.primary.withAlpha(16) : Colors.transparent);

    return AnimatedSize(
      key: ValueKey('tree-node:$normPath'),
      duration: animDur,
      alignment: Alignment.topCenter,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedSwitcher(
            duration: animDur,
            child: isRenaming
                ? _InlineNameInputRow(
                    key: ValueKey('rename-input:${_inlineEdit!.id}'),
                    indent: indent + 18.0,
                    isDirectory: node.entry.isDir,
                    initialText: _inlineEdit!.draftText,
                    selectStem: true,
                    errorText: _inlineEdit!.errorText,
                    onChanged: _onInlineTextChanged,
                    onSubmit: _submitInlineEdit,
                    onCancel: _cancelInlineEdit,
                  )
                : Material(
                    key: ValueKey(
                      isBusy ? 'node-busy:$normPath' : 'node-view:$normPath',
                    ),
                    color: bgColor,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onSecondaryTapDown: isBusy
                          ? null
                          : (d) => _showNodeContextMenu(node, d.globalPosition),
                      onLongPressStart: isBusy
                          ? null
                          : (d) => _showNodeContextMenu(node, d.globalPosition),
                      child: InkWell(
                        onTap: isBusy ? null : () => _toggle(node),
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 26),
                          padding: EdgeInsets.only(left: indent, right: 8),
                          child: Row(
                            children: [
                              if (node.entry.isDir)
                                Icon(
                                  node.expanded
                                      ? Icons.expand_more_rounded
                                      : Icons.chevron_right_rounded,
                                  size: 16,
                                  color: scheme.onSurfaceVariant,
                                )
                              else
                                const SizedBox(width: 16),
                              const SizedBox(width: 2),
                              Icon(icon, size: 16, color: iconColor),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  isBusy
                                      ? '${node.entry.name} · ${busyKind.label}'
                                      : (node.loading
                                            ? '${node.entry.name} …'
                                            : node.entry.name),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.bodySmall?.copyWith(
                                    fontWeight: isSelected || changeColor != null
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: isBusy
                                        ? scheme.onSurfaceVariant
                                        : nameColor,
                                    fontStyle: isBusy
                                        ? FontStyle.italic
                                        : FontStyle.normal,
                                  ),
                                ),
                              ),
                              if (isBusy || node.loading)
                                const Padding(
                                  padding: EdgeInsets.only(left: 6),
                                  child: ThrottledSpinner(
                                    size: 10,
                                    strokeWidth: 1.6,
                                  ),
                                ),
                              if (!isBusy && badge != null)
                                Tooltip(
                                  message: badgeTooltip ?? '',
                                  child: Container(
                                    width: 18,
                                    height: 16,
                                    margin: const EdgeInsets.only(left: 4),
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: changeColor!.withAlpha(40),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      badge,
                                      style: textTheme.labelSmall?.copyWith(
                                        fontWeight: FontWeight.w800,
                                        color: changeColor,
                                        fontSize: 10,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
          if (rowError != null)
            Padding(
              padding: EdgeInsets.only(
                left: indent + 24,
                right: 8,
                top: 1,
                bottom: 3,
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 12,
                    color: scheme.error,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      rowError,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.error,
                        fontSize: 11,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: () => setState(() => _rowErrors.remove(normPath)),
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(
                        Icons.close_rounded,
                        size: 12,
                        color: scheme.error,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (node.entry.isDir && node.error != null)
            Padding(
              key: ValueKey('tree-folder-error:$normPath'),
              padding: EdgeInsets.only(
                left: indent + 24,
                right: 8,
                top: 1,
                bottom: 3,
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 12,
                    color: scheme.error,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      node.error == 'Không tải được thư mục'
                          ? 'Không tải được thư mục'
                          : 'Không tải được thư mục: ${node.error!}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.error,
                        fontSize: 11,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: node.loading ? null : () => _retryFolder(node),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(0, 22),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      foregroundColor: scheme.error,
                      textStyle: textTheme.labelSmall?.copyWith(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    child: const Text('Thử lại'),
                  ),
                ],
              ),
            ),
          if (node.entry.isDir &&
              node.expanded &&
              !node.loading &&
              node.error == null &&
              node.children != null &&
              node.children!.isEmpty &&
              !(_inlineEdit != null &&
                  _inlineEdit!.isCreate &&
                  _inlineEdit!.parentPath == normPath))
            Padding(
              key: ValueKey('tree-empty:$normPath'),
              padding: EdgeInsets.only(
                left: indent + 24,
                right: 8,
                top: 2,
                bottom: 4,
              ),
              child: Text(
                'Thư mục trống',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                  fontSize: 11,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolbarIconButton extends StatelessWidget {
  const _ToolbarIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints.tightFor(width: 28, height: 26),
      padding: EdgeInsets.zero,
      icon: Icon(icon, size: 16),
      onPressed: onPressed,
    );
  }
}

class _MenuItemLabel extends StatelessWidget {
  const _MenuItemLabel({
    required this.icon,
    required this.label,
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final color = destructive ? scheme.error : scheme.onSurface;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: destructive ? scheme.error : scheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

class _InlineNameInputRow extends StatefulWidget {
  const _InlineNameInputRow({
    super.key,
    required this.indent,
    required this.isDirectory,
    required this.initialText,
    required this.selectStem,
    required this.errorText,
    required this.onChanged,
    required this.onSubmit,
    required this.onCancel,
  });

  final double indent;
  final bool isDirectory;
  final String initialText;
  final bool selectStem;
  final String? errorText;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmit;
  final VoidCallback onCancel;

  @override
  State<_InlineNameInputRow> createState() => _InlineNameInputRowState();
}

class _InlineNameInputRowState extends State<_InlineNameInputRow> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialText);
    if (widget.selectStem && widget.initialText.isNotEmpty) {
      _controller.selection = _selectionForRename(
        widget.initialText,
        widget.isDirectory,
      );
    } else if (widget.initialText.isNotEmpty) {
      _controller.selection = TextSelection.collapsed(
        offset: widget.initialText.length,
      );
    }
    _focusNode = FocusNode(onKeyEvent: _handleKeyEvent);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_disposed && _focusNode.context != null) {
        _focusNode.requestFocus();
      }
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onCancel();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _disposed = true;
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final hasError = widget.errorText != null && widget.errorText!.isNotEmpty;

    return Padding(
      padding: EdgeInsets.only(left: widget.indent, right: 8, top: 2, bottom: 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                widget.isDirectory
                    ? Icons.folder_rounded
                    : Icons.insert_drive_file_outlined,
                size: 16,
                color: hasError ? scheme.error : scheme.primary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: SizedBox(
                  height: 26,
                  child: TextField(
                    controller: _controller,
                    focusNode: _focusNode,
                    autofocus: true,
                    style: textTheme.bodySmall,
                    textInputAction: TextInputAction.done,
                    onChanged: widget.onChanged,
                    onSubmitted: widget.onSubmit,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: widget.isDirectory
                          ? 'Tên thư mục mới'
                          : 'Tên tệp mới',
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      filled: true,
                      fillColor: scheme.surfaceContainerHigh,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(
                          color: hasError ? scheme.error : scheme.primary,
                        ),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(
                          color: hasError ? scheme.error : scheme.primary,
                        ),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(4),
                        borderSide: BorderSide(
                          color: hasError ? scheme.error : scheme.primary,
                          width: 1.4,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              InkWell(
                onTap: widget.onCancel,
                child: Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          if (hasError)
            Padding(
              padding: const EdgeInsets.only(left: 22, top: 2),
              child: Text(
                widget.errorText!,
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.error,
                  fontSize: 11,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
