import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_controller.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';

/// Giới hạn tối đa cho phép mở trong trình soạn thảo (2 MB).
/// Tệp lớn hơn, bị cắt ngắn (`truncated`), nhị phân hoặc ảnh sẽ mở ở chế độ chỉ xem.
const int kExploreMaxEditableBytes = 2 * 1024 * 1024;

/// Độ rộng mặc định và tối thiểu cho cột cây thư mục trên desktop.
const double kExploreDefaultSidebarWidth = 260.0;
const double kExploreMinSidebarWidth = 180.0;

/// Thời gian chờ tối đa cho các thao tác đọc/ghi tệp trên máy chủ.
const Duration kExploreFileOpTimeout = Duration(seconds: 20);

/// Tên tệp cấu hình bền vững lưu danh sách tab đang mở theo từng project.
const String kExploreWorkbenchConfigFile = 'muop_agent_explore_tabs.json';

/// Chế độ hiển thị nội dung của một tab tệp.
enum ExploreTabViewMode {
  edit('Soạn thảo'),
  viewLsp('Xem (LSP)'),
  diff('Thay đổi');

  const ExploreTabViewMode(this.label);
  final String label;
}

/// Trạng thái tải nội dung của một tab.
enum ExploreTabLoadStatus { loading, ready, error }

/// Chuẩn hóa đường dẫn (chỉ bỏ `/` thừa, không trim khoảng trắng).
String normalizeExplorePath(String path) {
  if (path.isEmpty) return '';
  final collapsed = path.contains('//')
      ? path.replaceAll(RegExp(r'/+'), '/')
      : path;
  var end = collapsed.length;
  while (end > 1 && collapsed[end - 1] == '/') {
    end--;
  }
  return collapsed.substring(0, end);
}

/// Khóa định danh workbench Explore theo cặp `(serverAddress, projectRoot)`
/// để hai máy chủ có cùng đường dẫn dự án không dùng chung tab/bản nháp.
@immutable
class ExploreWorkbenchKey {
  ExploreWorkbenchKey({
    required String serverAddress,
    required String projectRoot,
  }) : serverAddress = serverAddress.trim(),
       projectRoot = normalizeExplorePath(projectRoot);

  final String serverAddress;
  final String projectRoot;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExploreWorkbenchKey &&
          serverAddress == other.serverAddress &&
          projectRoot == other.projectRoot;

  @override
  int get hashCode => Object.hash(serverAddress, projectRoot);

  @override
  String toString() => 'ExploreWorkbenchKey($serverAddress, $projectRoot)';
}

/// Lấy thư mục cha của [path].
String exploreParentOf(String path) {
  final norm = normalizeExplorePath(path);
  if (norm == '/') return '/';
  final slash = norm.lastIndexOf('/');
  if (slash <= 0) return '/';
  return norm.substring(0, slash);
}

/// Lấy tên tệp cuối cùng từ [path].
String exploreBaseName(String path) {
  final norm = normalizeExplorePath(path);
  if (norm == '/') return '/';
  final slash = norm.lastIndexOf('/');
  return slash >= 0 ? norm.substring(slash + 1) : norm;
}

// Ký tự NUL phân cách khóa bản nháp với đường dẫn thật (tên tệp không chứa NUL).
const _draftKeySeparator = '\u0000';

/// Đường dẫn tương đối so với [projectRoot] để hiển thị breadcrumb.
String exploreRelativePath(String path, String projectRoot) {
  final normPath = normalizeExplorePath(path.split(_draftKeySeparator).first);
  final normRoot = normalizeExplorePath(projectRoot);
  if (normPath == normRoot) return exploreBaseName(normPath);
  if (normRoot == '/') {
    return normPath.startsWith('/') ? normPath.substring(1) : normPath;
  }
  final prefix = '$normRoot/';
  if (normPath.startsWith(prefix)) {
    return normPath.substring(prefix.length);
  }
  return normPath;
}

/// Nhà cung cấp repository đọc/ghi tệp máy chủ (có thể override khi test).
final exploreServerFilesRepositoryProvider = Provider<ServerFilesRepository>(
  (ref) => AppDependencies.serverFiles,
);

/// Nhà cung cấp repository theo dõi thư mục explorer (có thể override khi test).
final exploreRepositoryProvider = Provider<ExploreRepository>(
  (ref) => AppDependencies.explore,
);

/// Trạng thái bất biến của một tab trong workbench Explore.
@immutable
class ExploreTabState {
  const ExploreTabState({
    required this.id,
    required this.path,
    required this.name,
    this.loadStatus = ExploreTabLoadStatus.loading,
    this.loadError,
    this.isReadOnlyViewer = false,
    this.readOnlyReason,
    this.viewMode = ExploreTabViewMode.edit,
    this.size = 0,
    this.mtimeMs = 0,
    this.isDirty = false,
    this.isSaving = false,
    this.isReloading = false,
    this.isDeletedOnServer = false,
    this.hasConflict = false,
    this.wasRecreatedOnServer = false,
    this.saveError,
    this.infoNotice,
    this.infoIsWarning = false,
    this.viewerRevision = 0,
  });

  /// Định danh ổn định của tab (không đổi khi đổi tên tệp/thư mục).
  final String id;
  final String path;
  final String name;
  final ExploreTabLoadStatus loadStatus;
  final String? loadError;
  final bool isReadOnlyViewer;
  final String? readOnlyReason;
  final ExploreTabViewMode viewMode;
  final int size;
  final int mtimeMs;
  final bool isDirty;
  final bool isSaving;
  final bool isReloading;
  final bool isDeletedOnServer;
  final bool hasConflict;
  final bool wasRecreatedOnServer;
  final String? saveError;
  final String? infoNotice;
  final bool infoIsWarning;
  final int viewerRevision;

  bool get isDetachedDraft => path.contains(_draftKeySeparator);
  String get filePath => path.split(_draftKeySeparator).first;
  bool get isBusy => isSaving || isReloading;

  bool get canEdit =>
      loadStatus == ExploreTabLoadStatus.ready && !isReadOnlyViewer;

  ExploreTabState copyWith({
    String? path,
    String? name,
    ExploreTabLoadStatus? loadStatus,
    String? loadError,
    bool clearLoadError = false,
    bool? isReadOnlyViewer,
    String? readOnlyReason,
    bool clearReadOnlyReason = false,
    ExploreTabViewMode? viewMode,
    int? size,
    int? mtimeMs,
    bool? isDirty,
    bool? isSaving,
    bool? isReloading,
    bool? isDeletedOnServer,
    bool? hasConflict,
    bool? wasRecreatedOnServer,
    String? saveError,
    bool clearSaveError = false,
    String? infoNotice,
    bool clearInfoNotice = false,
    bool? infoIsWarning,
    int? viewerRevision,
  }) {
    return ExploreTabState(
      id: id,
      path: path ?? this.path,
      name: name ?? this.name,
      loadStatus: loadStatus ?? this.loadStatus,
      loadError: clearLoadError ? null : (loadError ?? this.loadError),
      isReadOnlyViewer: isReadOnlyViewer ?? this.isReadOnlyViewer,
      readOnlyReason: clearReadOnlyReason
          ? null
          : (readOnlyReason ?? this.readOnlyReason),
      viewMode: viewMode ?? this.viewMode,
      size: size ?? this.size,
      mtimeMs: mtimeMs ?? this.mtimeMs,
      isDirty: isDirty ?? this.isDirty,
      isSaving: isSaving ?? this.isSaving,
      isReloading: isReloading ?? this.isReloading,
      isDeletedOnServer: isDeletedOnServer ?? this.isDeletedOnServer,
      hasConflict: hasConflict ?? this.hasConflict,
      wasRecreatedOnServer: wasRecreatedOnServer ?? this.wasRecreatedOnServer,
      saveError: clearSaveError ? null : (saveError ?? this.saveError),
      infoNotice: clearInfoNotice ? null : (infoNotice ?? this.infoNotice),
      infoIsWarning: infoIsWarning ?? this.infoIsWarning,
      viewerRevision: viewerRevision ?? this.viewerRevision,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExploreTabState &&
          id == other.id &&
          path == other.path &&
          name == other.name &&
          loadStatus == other.loadStatus &&
          loadError == other.loadError &&
          isReadOnlyViewer == other.isReadOnlyViewer &&
          readOnlyReason == other.readOnlyReason &&
          viewMode == other.viewMode &&
          size == other.size &&
          mtimeMs == other.mtimeMs &&
          isDirty == other.isDirty &&
          isSaving == other.isSaving &&
          isReloading == other.isReloading &&
          isDeletedOnServer == other.isDeletedOnServer &&
          hasConflict == other.hasConflict &&
          wasRecreatedOnServer == other.wasRecreatedOnServer &&
          saveError == other.saveError &&
          infoNotice == other.infoNotice &&
          infoIsWarning == other.infoIsWarning &&
          viewerRevision == other.viewerRevision;

  @override
  int get hashCode => Object.hash(
    id,
    path,
    name,
    loadStatus,
    loadError,
    isReadOnlyViewer,
    readOnlyReason,
    viewMode,
    size,
    mtimeMs,
    isDirty,
    isSaving,
    isReloading,
    isDeletedOnServer,
    hasConflict,
    wasRecreatedOnServer,
    saveError,
    infoNotice,
    infoIsWarning,
    viewerRevision,
  );
}

/// Trạng thái tổng thể của workbench Explore cho một cặp `(serverAddress, projectRoot)`.
@immutable
class ExploreWorkbenchState {
  const ExploreWorkbenchState({
    required this.projectRoot,
    this.serverAddress = '',
    this.tabs = const [],
    this.activePath,
    this.sidebarCollapsed = false,
    this.sidebarWidth = kExploreDefaultSidebarWidth,
    this.mobileShowingEditor = false,
  });

  final String projectRoot;
  final String serverAddress;
  final List<ExploreTabState> tabs;
  final String? activePath;
  final bool sidebarCollapsed;
  final double sidebarWidth;
  final bool mobileShowingEditor;

  int get activeIndex {
    final active = activePath;
    if (active == null) return -1;
    return tabs.indexWhere((t) => t.path == active);
  }

  ExploreTabState? get activeTab {
    final idx = activeIndex;
    if (idx < 0 || idx >= tabs.length) return null;
    return tabs[idx];
  }

  bool get hasDirtyTabs => tabs.any((t) => t.isDirty);

  ExploreTabState? tabByPath(String path) {
    final norm = normalizeExplorePath(path);
    for (final tab in tabs) {
      if (tab.path == norm) return tab;
    }
    return null;
  }

  ExploreWorkbenchState copyWith({
    List<ExploreTabState>? tabs,
    String? activePath,
    bool clearActivePath = false,
    bool? sidebarCollapsed,
    double? sidebarWidth,
    bool? mobileShowingEditor,
  }) {
    return ExploreWorkbenchState(
      projectRoot: projectRoot,
      serverAddress: serverAddress,
      tabs: tabs != null ? List<ExploreTabState>.unmodifiable(tabs) : this.tabs,
      activePath: clearActivePath ? null : (activePath ?? this.activePath),
      sidebarCollapsed: sidebarCollapsed ?? this.sidebarCollapsed,
      sidebarWidth: sidebarWidth ?? this.sidebarWidth,
      mobileShowingEditor: mobileShowingEditor ?? this.mobileShowingEditor,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExploreWorkbenchState &&
          projectRoot == other.projectRoot &&
          serverAddress == other.serverAddress &&
          listEquals(tabs, other.tabs) &&
          activePath == other.activePath &&
          sidebarCollapsed == other.sidebarCollapsed &&
          sidebarWidth == other.sidebarWidth &&
          mobileShowingEditor == other.mobileShowingEditor;

  @override
  int get hashCode => Object.hash(
    projectRoot,
    serverAddress,
    Object.hashAll(tabs),
    activePath,
    sidebarCollapsed,
    sidebarWidth,
    mobileShowingEditor,
  );
}

class _TabBuffer {
  _TabBuffer({required this.controller});

  final CodeEditorController controller;
  VoidCallback? controllerListener;
  VoidCallback? vScrollListener;
  VoidCallback? hScrollListener;
  double verticalScrollOffset = 0;
  double horizontalScrollOffset = 0;
  int operationGeneration = 0;
  int externalCheckGeneration = 0;
  bool needsExplicitOverwrite = false;
  String lastLoadedText = '';

  int invalidatePendingOperations() {
    externalCheckGeneration++;
    return ++operationGeneration;
  }

  void detachScrollListeners() {
    if (vScrollListener != null) {
      controller.scrollController.verticalScroller.removeListener(
        vScrollListener!,
      );
      vScrollListener = null;
    }
    if (hScrollListener != null) {
      controller.scrollController.horizontalScroller.removeListener(
        hScrollListener!,
      );
      hScrollListener = null;
    }
  }

  void dispose() {
    invalidatePendingOperations();
    detachScrollListeners();
    if (controllerListener != null) {
      controller.removeListener(controllerListener!);
      controllerListener = null;
    }
    controller.dispose();
  }
}

/// Hàng đợi tuần tự hóa thao tác đọc/ghi `muop_agent_explore_tabs.json`
/// theo từng `ProviderContainer` để nhiều workbench (khác máy chủ / khác dự án)
/// không ghi đè lẫn nhau và không rò Zone giữa các test.
class _ExploreStoreQueue {
  Future<void> _chain = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _chain = _chain.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

final _exploreStoreQueueProvider = Provider<_ExploreStoreQueue>(
  (ref) => _ExploreStoreQueue(),
);

/// Provider không autoDispose, khóa theo `(serverAddress, projectRoot)`, để giữ nguyên
/// tab và bản đang soạn dở theo từng máy chủ mà không lẫn nháp giữa các máy chủ.
final exploreWorkbenchProvider =
    NotifierProvider.family<
      ExploreWorkbenchNotifier,
      ExploreWorkbenchState,
      ExploreWorkbenchKey
    >(ExploreWorkbenchNotifier.new);

class ExploreWorkbenchNotifier extends Notifier<ExploreWorkbenchState> {
  ExploreWorkbenchNotifier(this.workbenchKey);

  static int _nextTabId = 1;
  static int _nextProbeToken = 1;

  static String _allocateTabId() => 'tab-${_nextTabId++}';

  Future<T> _serializedStoreIo<T>(Future<T> Function() action) =>
      ref.read(_exploreStoreQueueProvider).run(action);

  final ExploreWorkbenchKey workbenchKey;

  late final String _projectRoot;
  late final String _keyServerAddress;
  final Map<String, _TabBuffer> _buffers = {};
  final Map<String, int> _watchedParentCounts = {};
  final Map<String, int> _pendingCreatedProbes = {};
  bool _persistRunning = false;
  bool _persistAgain = false;

  @visibleForTesting
  bool get isPersisting => _persistRunning || _persistAgain;

  @visibleForTesting
  bool get isHydrated => _hydrated;

  StreamSubscription<String>? _exploreSub;
  late ExploreRepository _activeExploreRepo;
  String? _overrideServerAddress;
  ServerFilesRepository? _overrideFilesRepo;
  ExploreRepository? _overrideExploreRepo;
  bool _disposed = false;
  bool _hydrated = false;
  bool _userModifiedTabs = false;

  ServerFilesRepository get _filesRepo =>
      _overrideFilesRepo ?? ref.read(exploreServerFilesRepositoryProvider);

  ExploreRepository get _exploreRepo => _activeExploreRepo;

  /// Trả địa chỉ máy chủ gắn với phiên bản workbench này.
  /// Nếu khóa provider có `serverAddress` thì luôn cố định dùng địa chỉ đó.
  String _resolveServerAddress() {
    if (_keyServerAddress.isNotEmpty) return _keyServerAddress;
    final override = _overrideServerAddress?.trim() ?? '';
    if (override.isNotEmpty) return override;
    return ref.read(serverAddressProvider).trim();
  }

  @override
  ExploreWorkbenchState build() {
    _projectRoot = workbenchKey.projectRoot;
    _keyServerAddress = workbenchKey.serverAddress;
    _activeExploreRepo =
        _overrideExploreRepo ?? ref.read(exploreRepositoryProvider);
    _disposed = false;
    _hydrated = false;
    _userModifiedTabs = false;

    _attachExploreSubscription();
    ref.onDispose(_disposeResources);
    unawaited(_hydrateFromStore());

    return ExploreWorkbenchState(
      projectRoot: _projectRoot,
      serverAddress: _keyServerAddress,
    );
  }

  /// Đồng bộ repository tùy chọn (và địa chỉ máy chủ chỉ khi khóa provider chưa chỉ định).
  void configure({
    String? serverAddress,
    ServerFilesRepository? filesRepository,
    ExploreRepository? exploreRepository,
  }) {
    if (_keyServerAddress.isEmpty &&
        serverAddress != null &&
        serverAddress.trim().isNotEmpty) {
      _overrideServerAddress = serverAddress.trim();
    }
    if (filesRepository != null) {
      _overrideFilesRepo = filesRepository;
    }
    if (exploreRepository != null &&
        !identical(exploreRepository, _overrideExploreRepo)) {
      _rebindExploreRepository(exploreRepository);
    }
  }

  void _attachExploreSubscription() {
    _exploreSub?.cancel();
    _exploreSub = _exploreRepo.changedRooms.listen(_onExploreRoomChanged);
  }

  void _rebindExploreRepository(ExploreRepository nextRepo) {
    final oldRepo = _activeExploreRepo;
    final watchedParents = _watchedParentCounts.keys.toList();
    for (final parent in watchedParents) {
      oldRepo.unwatch(parent);
    }
    _overrideExploreRepo = nextRepo;
    _activeExploreRepo = nextRepo;
    _attachExploreSubscription();
    for (final parent in watchedParents) {
      nextRepo.watch(parent);
    }
  }

  void _disposeResources() {
    _disposed = true;
    _exploreSub?.cancel();
    _exploreSub = null;
    for (final parent in _watchedParentCounts.keys.toList()) {
      _activeExploreRepo.unwatch(parent);
    }
    _watchedParentCounts.clear();
    for (final buf in _buffers.values) {
      buf.dispose();
    }
    _buffers.clear();
  }

  /// Lấy bộ đệm [CodeEditorController] của tab [path].
  CodeEditorController? controllerFor(String path) =>
      _buffers[normalizeExplorePath(path)]?.controller;

  /// Lấy vị trí cuộn đã lưu gần nhất của tab [path] để khôi phục khi quay lại tab.
  ({double vertical, double horizontal}) scrollOffsetsFor(String path) {
    final buf = _buffers[normalizeExplorePath(path)];
    if (buf == null) return (vertical: 0, horizontal: 0);
    return (
      vertical: buf.verticalScrollOffset,
      horizontal: buf.horizontalScrollOffset,
    );
  }

  /// Lưu lại vị trí cuộn hiện tại của tab [path].
  void recordScrollOffsets(
    String path, {
    required double vertical,
    required double horizontal,
  }) {
    final buf = _buffers[normalizeExplorePath(path)];
    if (buf == null) return;
    buf.verticalScrollOffset = vertical;
    buf.horizontalScrollOffset = horizontal;
  }

  void _watchParentOf(String path) {
    final parent = exploreParentOf(path);
    final prev = _watchedParentCounts[parent] ?? 0;
    _watchedParentCounts[parent] = prev + 1;
    if (prev == 0) {
      _exploreRepo.watch(parent);
    }
  }

  void _unwatchParentOf(String path) {
    final parent = exploreParentOf(path);
    final prev = _watchedParentCounts[parent] ?? 0;
    if (prev <= 1) {
      _watchedParentCounts.remove(parent);
      if (prev == 1) {
        _exploreRepo.unwatch(parent);
      }
    } else {
      _watchedParentCounts[parent] = prev - 1;
    }
  }

  _TabBuffer _createBuffer(String path) {
    final controller = CodeEditorController();
    final buffer = _TabBuffer(controller: controller);
    buffer.controllerListener = () {
      if (_disposed) return;
      final currentPath = _findPathForBuffer(buffer);
      if (currentPath == null) return;
      final tab = state.tabByPath(currentPath);
      if (tab == null) return;
      final nextDirty = controller.isDirty;
      if (nextDirty != tab.isDirty) {
        _updateTab(currentPath, (t) => t.copyWith(isDirty: nextDirty));
      }
    };
    controller.addListener(buffer.controllerListener!);

    buffer.vScrollListener = () {
      final scroller = controller.scrollController.verticalScroller;
      if (scroller.hasClients) {
        buffer.verticalScrollOffset = scroller.offset;
      }
    };
    buffer.hScrollListener = () {
      final scroller = controller.scrollController.horizontalScroller;
      if (scroller.hasClients) {
        buffer.horizontalScrollOffset = scroller.offset;
      }
    };
    controller.scrollController.verticalScroller.addListener(
      buffer.vScrollListener!,
    );
    controller.scrollController.horizontalScroller.addListener(
      buffer.hScrollListener!,
    );
    return buffer;
  }

  String? _findPathForBuffer(_TabBuffer target) {
    for (final entry in _buffers.entries) {
      if (identical(entry.value, target)) return entry.key;
    }
    return null;
  }

  bool _isCurrentOperation(String path, _TabBuffer buffer, int generation) =>
      !_disposed &&
      identical(_buffers[path], buffer) &&
      buffer.operationGeneration == generation;

  void _updateTab(
    String path,
    ExploreTabState Function(ExploreTabState current) transform,
  ) {
    if (_disposed) return;
    final norm = normalizeExplorePath(path);
    final idx = state.tabs.indexWhere((t) => t.path == norm);
    if (idx < 0) return;
    final current = state.tabs[idx];
    final updated = transform(current);
    if (updated == current) return;
    final nextTabs = List<ExploreTabState>.of(state.tabs);
    nextTabs[idx] = updated;
    state = state.copyWith(tabs: nextTabs);
  }

  /// Mở tệp trong tab mới (hoặc chuyển tới tab đã mở).
  Future<void> openFile(
    String rawPath, {
    bool activate = true,
    bool enterMobileEditor = true,
    bool persist = true,
  }) async {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    if (path.contains(_draftKeySeparator)) return;

    if (persist) {
      _userModifiedTabs = true;
    }

    final existing = state.tabByPath(path);
    if (existing != null) {
      if (activate) {
        state = state.copyWith(
          activePath: path,
          mobileShowingEditor: enterMobileEditor
              ? true
              : state.mobileShowingEditor,
        );
        if (persist) unawaited(_persistToStore());
      }
      return;
    }

    final buffer = _createBuffer(path);
    _buffers[path] = buffer;
    _watchParentOf(path);

    final newTab = ExploreTabState(
      id: _allocateTabId(),
      path: path,
      name: exploreBaseName(path),
      loadStatus: ExploreTabLoadStatus.loading,
    );
    final nextTabs = [...state.tabs, newTab];
    state = state.copyWith(
      tabs: nextTabs,
      activePath: activate ? path : (state.activePath ?? path),
      mobileShowingEditor: activate && enterMobileEditor
          ? true
          : state.mobileShowingEditor,
    );

    if (persist) {
      unawaited(_persistToStore());
    }

    await _loadTabContent(path, buffer: buffer);
  }

  Future<void> _loadTabContent(
    String path, {
    required _TabBuffer buffer,
    bool isReload = false,
  }) async {
    final address = _resolveServerAddress();
    final generation = buffer.invalidatePendingOperations();
    String? reloadStartText;
    if (isReload) {
      final currentTab = state.tabByPath(path);
      if (currentTab == null) return;
      if (currentTab.loadStatus == ExploreTabLoadStatus.error) {
        _updateTab(
          path,
          (t) => t.copyWith(
            loadStatus: ExploreTabLoadStatus.loading,
            clearLoadError: true,
            isReloading: true,
          ),
        );
      } else {
        if (!currentTab.isReadOnlyViewer) {
          reloadStartText = buffer.controller.textForSave;
        }
        _updateTab(
          path,
          (t) => t.copyWith(
            isReloading: true,
            clearSaveError: true,
            clearInfoNotice: true,
          ),
        );
      }
    }

    ServerFileReadResponse res;
    try {
      res = await _filesRepo
          .readServerFile(address: address, path: path)
          .timeout(kExploreFileOpTimeout);
    } on TimeoutException {
      res = ServerFileReadResponse(
        ok: false,
        path: path,
        name: exploreBaseName(path),
        size: 0,
        isBinary: false,
        content: '',
        gitDiff: '',
        error: 'Quá thời gian phản hồi từ máy chủ',
      );
    } catch (e) {
      res = ServerFileReadResponse(
        ok: false,
        path: path,
        name: exploreBaseName(path),
        size: 0,
        isBinary: false,
        content: '',
        gitDiff: '',
        error: '$e',
      );
    }

    if (!_isCurrentOperation(path, buffer, generation)) return;

    final currentTab = state.tabByPath(path);
    if (currentTab == null) return;

    // B7: Nếu người dùng gõ thêm trong lúc GET reload đang chờ (buffer khác ảnh chụp
    // lúc bắt đầu), KHÔNG ghi đè nội dung/lịch sử hoàn tác; chuyển sang trạng thái conflict.
    if (isReload &&
        res.ok &&
        reloadStartText != null &&
        buffer.controller.textForSave != reloadStartText) {
      buffer.needsExplicitOverwrite =
          res.mtimeMs <= 0 || res.mtimeMs == currentTab.mtimeMs;
      _updateTab(
        path,
        (t) => t.copyWith(
          isReloading: false,
          hasConflict: true,
          isDeletedOnServer: false,
          wasRecreatedOnServer: false,
          clearSaveError: true,
          clearInfoNotice: true,
          infoIsWarning: false,
        ),
      );
      return;
    }

    _applyReadResponse(
      path,
      buffer,
      res,
      isReload: isReload,
      preserveDraft:
          isReload &&
          (currentTab.wasRecreatedOnServer ||
              currentTab.hasConflict ||
              buffer.controller.isDirty),
    );
  }

  void _applyReadResponse(
    String path,
    _TabBuffer buffer,
    ServerFileReadResponse res, {
    bool isReload = false,
    bool preserveDraft = false,
    String? infoNotice,
    bool infoIsWarning = false,
  }) {
    if (!res.ok) {
      final errMsg = res.error.trim().isNotEmpty
          ? res.error.trim()
          : 'Không thể mở tệp';
      if (isReload) {
        final tab = state.tabByPath(path);
        if (tab != null && tab.loadStatus == ExploreTabLoadStatus.ready) {
          _updateTab(
            path,
            (t) => t.copyWith(
              isReloading: false,
              infoNotice: 'Không tải lại được tệp: $errMsg',
              infoIsWarning: true,
            ),
          );
          return;
        }
      }
      _updateTab(
        path,
        (t) => t.copyWith(
          loadStatus: ExploreTabLoadStatus.error,
          loadError: errMsg,
          isReloading: false,
        ),
      );
      return;
    }

    final isReadOnlyViewer = _shouldUseReadOnlyViewer(res);
    var targetBuffer = buffer;
    final draft = preserveDraft && buffer.controller.isDirty
        ? buffer.controller.textForSave
        : null;
    final needsDraftTab =
        draft != null &&
        (isReadOnlyViewer ||
            draft.contains('\r\n') != res.content.contains('\r\n'));
    if (needsDraftTab) {
      final oldTab = state.tabByPath(path)!;
      final detached = _detachDraft(oldTab, buffer);
      final viewerTab = ExploreTabState(
        id: _allocateTabId(),
        path: path,
        name: oldTab.name,
      );
      targetBuffer = _createBuffer(path);
      _buffers[path] = targetBuffer;
      infoNotice = 'Bản nháp được giữ trong tab ${detached.name}';
      state = state.copyWith(
        tabs: [
          for (final tab in state.tabs)
            if (tab.id == oldTab.id) ...[detached, viewerTab] else tab,
        ],
      );
    }
    targetBuffer.needsExplicitOverwrite = false;
    if (!isReadOnlyViewer) {
      final controller = targetBuffer.controller;
      targetBuffer.lastLoadedText = res.content;
      final serverLineEnding = res.content.contains('\r\n') ? '\r\n' : '\n';
      final canPreserveUndoInPlace =
          draft != null &&
          !needsDraftTab &&
          controller.lineEnding == serverLineEnding &&
          res.content.length <= kLargeEditorFileBytes;
      if (canPreserveUndoInPlace) {
        // Giữ nguyên lịch sử hoàn tác hiện có; bước Hoàn tác đầu tiên lấy lại bản nháp.
        if (controller.textForSave != res.content) {
          controller.text = res.content;
          infoNotice = 'Dùng Hoàn tác để lấy lại bản nháp';
        }
        controller.markSaved(res.content);
      } else {
        controller.setBaseline(res.content);
        if (draft != null &&
            !needsDraftTab &&
            controller.textForSave != draft) {
          // Nội dung máy chủ là mốc đã lưu. Hoàn tác lần đầu lấy lại bản nháp.
          controller.text = draft;
          controller.text = res.content;
          infoNotice = 'Dùng Hoàn tác để lấy lại bản nháp';
        }
      }
    } else {
      targetBuffer.lastLoadedText = '';
    }

    _updateTab(path, (t) {
      final nextMode = isReadOnlyViewer
          ? ExploreTabViewMode.viewLsp
          : (t.isReadOnlyViewer || preserveDraft
                ? ExploreTabViewMode.edit
                : t.viewMode);
      return t.copyWith(
        loadStatus: ExploreTabLoadStatus.ready,
        clearLoadError: true,
        isReadOnlyViewer: isReadOnlyViewer,
        readOnlyReason: isReadOnlyViewer ? 'Tệp này chỉ xem được' : null,
        clearReadOnlyReason: !isReadOnlyViewer,
        viewMode: nextMode,
        size: res.size,
        mtimeMs: res.mtimeMs,
        isDirty: false,
        isReloading: false,
        isDeletedOnServer: false,
        hasConflict: false,
        wasRecreatedOnServer: false,
        clearSaveError: true,
        infoNotice: infoNotice,
        clearInfoNotice: infoNotice == null,
        infoIsWarning: infoIsWarning,
        viewerRevision: t.viewerRevision + 1,
      );
    });
  }

  static bool _shouldUseReadOnlyViewer(ServerFileReadResponse res) {
    return res.isImageFile ||
        res.isBinary ||
        res.truncated ||
        res.size > kExploreMaxEditableBytes;
  }

  /// Chọn tab đang mở theo đường dẫn.
  void selectTab(String rawPath, {bool enterMobileEditor = true}) {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    if (state.tabByPath(path) == null) return;
    if (state.activePath == path &&
        (!enterMobileEditor || state.mobileShowingEditor)) {
      return;
    }
    _userModifiedTabs = true;
    state = state.copyWith(
      activePath: path,
      mobileShowingEditor: enterMobileEditor ? true : state.mobileShowingEditor,
    );
    unawaited(_persistToStore());
  }

  /// Chuyển sang tab kế tiếp / trước đó (`Ctrl/Cmd+Tab`, `Ctrl/Cmd+PageUp/Down`).
  void selectRelativeTab(int delta) {
    if (_disposed || state.tabs.length <= 1) return;
    final currentIdx = state.activeIndex;
    final base = currentIdx < 0 ? 0 : currentIdx;
    final nextIdx = (base + delta) % state.tabs.length;
    final wrapped = nextIdx < 0 ? nextIdx + state.tabs.length : nextIdx;
    selectTab(state.tabs[wrapped].path, enterMobileEditor: false);
  }

  /// Đóng tab ngay lập tức (không hỏi — caller phải xác nhận trước nếu tab đang dirty).
  void forceCloseTab(String rawPath) {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    final idx = state.tabs.indexWhere((t) => t.path == path);
    if (idx < 0 || state.tabs[idx].isBusy) return;
    final tab = state.tabs[idx];

    _userModifiedTabs = true;
    final nextTabs = List<ExploreTabState>.of(state.tabs)..removeAt(idx);
    final buffer = _buffers.remove(path);
    buffer?.dispose();
    if (!tab.isDetachedDraft) _unwatchParentOf(path);

    String? nextActive = state.activePath;
    if (nextActive == path) {
      if (nextTabs.isEmpty) {
        nextActive = null;
      } else if (idx < nextTabs.length) {
        nextActive = nextTabs[idx].path;
      } else {
        nextActive = nextTabs.last.path;
      }
    }

    state = state.copyWith(
      tabs: nextTabs,
      activePath: nextActive,
      clearActivePath: nextActive == null,
      mobileShowingEditor: nextActive == null
          ? false
          : state.mobileShowingEditor,
    );
    unawaited(_persistToStore());
  }

  /// Đổi chế độ hiển thị của tab (`Soạn thảo | Xem (LSP) | Thay đổi`).
  void setViewMode(String rawPath, ExploreTabViewMode mode) {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    final tab = state.tabByPath(path);
    if (tab == null) return;
    if (tab.isDetachedDraft) return;
    if (tab.isReadOnlyViewer && mode == ExploreTabViewMode.edit) return;
    if (tab.viewMode == mode) return;
    _updateTab(
      path,
      (t) => t.copyWith(viewMode: mode, viewerRevision: t.viewerRevision + 1),
    );
  }

  /// Bật / tắt cột cây thư mục trên desktop (`Ctrl/Cmd+B`).
  void toggleSidebar() {
    if (_disposed) return;
    state = state.copyWith(sidebarCollapsed: !state.sidebarCollapsed);
    unawaited(_persistToStore());
  }

  /// Cập nhật độ rộng cột cây thư mục (mặc định 260px, tối thiểu 180px).
  void setSidebarWidth(double width, {bool persist = true}) {
    if (_disposed || !width.isFinite) return;
    final clamped = width < kExploreMinSidebarWidth
        ? kExploreMinSidebarWidth
        : width;
    if ((state.sidebarWidth - clamped).abs() < 0.5) return;
    state = state.copyWith(sidebarWidth: clamped);
    if (persist) {
      unawaited(_persistToStore());
    }
  }

  /// Đưa độ rộng cột cây thư mục về mặc định 260px.
  void resetSidebarWidth() => setSidebarWidth(kExploreDefaultSidebarWidth);

  /// Thoát màn soạn thảo toàn màn hình trên mobile để quay về cây thư mục.
  void exitMobileEditor() {
    if (_disposed || !state.mobileShowingEditor) return;
    state = state.copyWith(mobileShowingEditor: false);
  }

  /// Tải lại nội dung tab từ máy chủ (dùng cho nút 'Thử lại' khi lỗi tải hoặc 'Tải lại bản máy chủ' khi xung đột).
  Future<void> reloadTab(String rawPath) async {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    final tab = state.tabByPath(path);
    final buffer = _buffers[path];
    if (tab == null || tab.isBusy || tab.isDetachedDraft || buffer == null) {
      return;
    }
    await _loadTabContent(path, buffer: buffer, isReload: true);
  }

  /// Ẩn thông báo lỗi lưu hiện tại.
  void dismissSaveError(String rawPath) {
    _updateTab(rawPath, (t) => t.copyWith(clearSaveError: true));
  }

  /// Ẩn thông báo nhỏ / cảnh báo đối soát hiện tại.
  void dismissInfoNotice(String rawPath) {
    _updateTab(
      rawPath,
      (t) => t.copyWith(clearInfoNotice: true, infoIsWarning: false),
    );
  }

  /// Lưu ảnh chụp tại thời điểm bấm. Trả true khi cuối thao tác bộ đệm đã sạch.
  Future<bool> saveTab(
    String rawPath, {
    bool forceOverwrite = false,
    bool closeAfterSave = false,
    String? newName,
    String? tabId,
  }) async {
    if (_disposed) return false;
    final tab = tabId == null
        ? state.tabByPath(rawPath)
        : state.tabs.where((t) => t.id == tabId).firstOrNull;
    if (tab == null) return false;
    final initialPath = tab.path;
    final buffer = _buffers[initialPath];
    if (buffer == null || !tab.canEdit || tab.isBusy) return false;
    if (newName == null && (tab.isDetachedDraft || tab.wasRecreatedOnServer)) {
      return false;
    }
    if (!forceOverwrite &&
        tab.hasConflict &&
        (buffer.needsExplicitOverwrite || tab.mtimeMs <= 0)) {
      return false;
    }

    var writePath = initialPath;
    if (newName != null) {
      final name = newName.trim();
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('/') ||
          name.contains(_draftKeySeparator)) {
        _updateTab(
          initialPath,
          (t) => t.copyWith(saveError: 'Tên tệp không hợp lệ'),
        );
        return false;
      }
      final parent = exploreParentOf(tab.filePath);
      writePath = parent == '/' ? '/$name' : '$parent/$name';
      if (state.tabByPath(writePath) != null) {
        _updateTab(
          initialPath,
          (t) => t.copyWith(saveError: 'Tên này đã có tab đang mở'),
        );
        return false;
      }
    }

    final address = _resolveServerAddress();
    final controller = buffer.controller;
    final snapshotText = controller.textForSave;
    final shouldCreate = newName != null || tab.isDeletedOnServer;
    final expectedMtimeMs = forceOverwrite || shouldCreate || tab.mtimeMs <= 0
        ? null
        : tab.mtimeMs;

    final generation = buffer.invalidatePendingOperations();
    _updateTab(
      initialPath,
      (t) => t.copyWith(
        isSaving: true,
        clearSaveError: true,
        clearInfoNotice: true,
        infoIsWarning: false,
      ),
    );

    ServerFileOpResult res;
    try {
      res = await _filesRepo
          .writeServerFile(
            address: address,
            path: writePath,
            content: snapshotText,
            expectedMtimeMs: expectedMtimeMs,
            create: shouldCreate,
            createOnly: shouldCreate,
          )
          .timeout(kExploreFileOpTimeout);
    } on TimeoutException {
      res = const ServerFileOpResult(ok: false, errorCode: 'timeout');
    } catch (e) {
      res = ServerFileOpResult.networkError(path: writePath, error: '$e');
    }

    if (!_isCurrentOperation(initialPath, buffer, generation)) return false;

    final code = res.errorCode.trim().toLowerCase();
    final uncertainWrite = !res.ok && (code == 'network' || code == 'timeout');
    ServerFileReadResponse? verify;
    if (res.ok || uncertainWrite) {
      try {
        verify = await _filesRepo
            .readServerFile(address: address, path: writePath)
            .timeout(kExploreFileOpTimeout);
      } catch (_) {
        // Không đọc được bản đối soát. Giữ kết quả đã nhận từ lệnh ghi.
      }
    }
    if (!_isCurrentOperation(initialPath, buffer, generation)) return false;

    final fullText =
        verify != null &&
        verify.ok &&
        !verify.isBinary &&
        !verify.isImageFile &&
        !verify.truncated;
    final verifiedWrite =
        uncertainWrite && fullText && verify.content == snapshotText;
    if (!res.ok && !verifiedWrite) {
      final recreated =
          shouldCreate && code == 'exists' && writePath == initialPath;
      final deleted = !shouldCreate && code == 'not_found';
      final conflict = res.conflict || code == 'conflict';
      _updateTab(
        initialPath,
        (t) => t.copyWith(
          isSaving: false,
          isDeletedOnServer: deleted || t.isDeletedOnServer,
          wasRecreatedOnServer: recreated || t.wasRecreatedOnServer,
          hasConflict: conflict || (t.hasConflict && !deleted),
          clearSaveError: recreated || deleted || conflict,
          saveError: code == 'exists'
              ? 'Tên tệp đã tồn tại trên máy chủ'
              : _mapWriteError(res),
        ),
      );
      return false;
    }

    if (writePath != initialPath && state.tabByPath(writePath) != null) {
      _updateTab(
        initialPath,
        (t) => t.copyWith(
          isSaving: false,
          infoNotice: 'Đã lưu tệp mới nhưng tab đích đã được mở. Bản nháp vẫn còn ở đây',
          infoIsWarning: true,
        ),
      );
      return false;
    }

    final savedMtime = verifiedWrite ? verify.mtimeMs : res.mtimeMs;
    final savedSize = verifiedWrite ? verify.size : res.size;
    final conflict =
        res.ok &&
        verify != null &&
        verify.ok &&
        (verify.mtimeMs != savedMtime ||
            verify.size != savedSize ||
            (fullText && verify.content != snapshotText));
    buffer.needsExplicitOverwrite =
        conflict && (verify.mtimeMs <= 0 || verify.mtimeMs == savedMtime);

    buffer.lastLoadedText = snapshotText;
    controller.markSaved(snapshotText);
    if (!_isCurrentOperation(initialPath, buffer, generation)) return false;
    final clean = !controller.isDirty && controller.textForSave == snapshotText;
    final verifyFailed = verify == null || !verify.ok;
    const keptOpen = 'Bạn đã gõ thêm trong lúc lưu, tab chưa được đóng';
    final notice = closeAfterSave && !clean
        ? keptOpen
        : verifyFailed
        ? 'Đã lưu nhưng chưa đối soát được trạng thái từ máy chủ'
        : null;

    if (writePath != initialPath) {
      _buffers.remove(initialPath);
      _buffers[writePath] = buffer;
      if (!tab.isDetachedDraft) _unwatchParentOf(initialPath);
      _watchParentOf(writePath);
    }
    final savedTab = state
        .tabByPath(initialPath)!
        .copyWith(
          path: writePath,
          name: exploreBaseName(writePath),
          isSaving: false,
          isDirty: !clean,
          mtimeMs: savedMtime,
          size: savedSize,
          hasConflict: conflict,
          isDeletedOnServer: false,
          wasRecreatedOnServer: false,
          clearSaveError: true,
          infoNotice: notice,
          clearInfoNotice: notice == null,
          infoIsWarning: notice != null,
          viewerRevision: tab.viewerRevision + 1,
        );
    state = state.copyWith(
      tabs: [
        for (final current in state.tabs)
          current.id == tab.id ? savedTab : current,
      ],
      activePath: state.activePath == initialPath
          ? writePath
          : state.activePath,
    );
    if (writePath != initialPath) unawaited(_persistToStore());

    // Kiểm tra lại phiên và bộ đệm sau khi phát trạng thái đã lưu.
    if (!_isCurrentOperation(writePath, buffer, generation) ||
        state.tabByPath(writePath)!.isDeletedOnServer) {
      return false;
    }
    final stillClean =
        !controller.isDirty && controller.textForSave == snapshotText;
    if (closeAfterSave) {
      if (!stillClean) {
        _updateTab(
          writePath,
          (t) => t.copyWith(infoNotice: keptOpen, infoIsWarning: true),
        );
      } else if (!conflict) {
        forceCloseTab(writePath);
      }
    }
    return stillClean;
  }

  /// Xử lý sự kiện `explore:update` từ thư mục cha của các tab đang mở.
  void _onExploreRoomChanged(String room) {
    if (_disposed) return;
    final affected = state.tabs.where((tab) {
      if (tab.loadStatus != ExploreTabLoadStatus.ready) return false;
      if (tab.isBusy || tab.isDeletedOnServer) {
        return false;
      }
      final parent = exploreParentOf(tab.path);
      return _exploreRepo.roomOf(parent) == room;
    }).toList();

    for (final tab in affected) {
      unawaited(_checkExternalChange(tab.path));
    }
  }

  Future<void> _checkExternalChange(String path) async {
    final buffer = _buffers[path];
    if (_disposed || buffer == null) return;
    final initialTab = state.tabByPath(path);
    final startText =
        initialTab != null && !initialTab.isReadOnlyViewer
            ? buffer.controller.textForSave
            : null;
    final address = _resolveServerAddress();
    final checkGen = ++buffer.externalCheckGeneration;

    ServerFileReadResponse res;
    try {
      res = await _filesRepo
          .readServerFile(address: address, path: path)
          .timeout(kExploreFileOpTimeout);
    } catch (_) {
      return;
    }

    if (_disposed || checkGen != buffer.externalCheckGeneration) return;
    final currentPath = _findPathForBuffer(buffer);
    if (currentPath == null) return;
    final tab = state.tabByPath(currentPath);
    if (tab == null || tab.isBusy || tab.isDeletedOnServer) return;

    if (!res.ok) {
      final errLower = res.error.toLowerCase();
      if (errLower.contains('not found') ||
          errLower.contains('không tồn tại') ||
          errLower.contains('no such file')) {
        _updateTab(
          currentPath,
          (t) => t.copyWith(isDeletedOnServer: true, hasConflict: false),
        );
      }
      return;
    }

    final changedByMtime =
        tab.mtimeMs > 0 && res.mtimeMs > 0 && res.mtimeMs != tab.mtimeMs;
    final changedByContent =
        (tab.mtimeMs <= 0 || res.mtimeMs <= 0) &&
        !tab.isReadOnlyViewer &&
        res.content != buffer.lastLoadedText;
    final changedBySize =
        tab.isReadOnlyViewer && tab.size > 0 && res.size != tab.size;

    if (!changedByMtime && !changedByContent && !changedBySize) {
      return;
    }

    final editedDuringCheck =
        startText != null && buffer.controller.textForSave != startText;
    if (tab.isDirty || tab.hasConflict || editedDuringCheck) {
      _updateTab(
        currentPath,
        (t) => t.copyWith(hasConflict: true, clearSaveError: true),
      );
    } else {
      _applyReadResponse(
        currentPath,
        buffer,
        res,
        infoNotice: 'Tệp đã được cập nhật theo bản mới trên máy chủ',
        infoIsWarning: false,
      );
    }
  }

  /// Đồng bộ khi cây thư mục tạo mới một đường dẫn.
  /// Nếu là tệp mới (và chưa được `onOpenFile` mở ngay), mở tab mới; bỏ qua nếu là thư mục.
  void onPathCreated(String rawPath) {
    if (_disposed) return;
    final path = normalizeExplorePath(rawPath);
    if (path.isEmpty) return;

    if (state.tabByPath(path) != null) {
      selectTab(path);
      return;
    }

    if (_pendingCreatedProbes.containsKey(path)) return;
    final address = _resolveServerAddress();
    final token = _nextProbeToken++;
    _pendingCreatedProbes[path] = token;
    Future<void>.microtask(() async {
      try {
        if (_disposed || _pendingCreatedProbes[path] != token) return;
        // Nếu ProjectTreeExplorer đã gọi onOpenFile đồng bộ ngay sau onPathCreated thì không đọc trùng.
        if (state.tabByPath(path) != null) return;

        ServerFileReadResponse res;
        try {
          res = await _filesRepo
              .readServerFile(address: address, path: path)
              .timeout(kExploreFileOpTimeout);
        } catch (_) {
          return;
        }
        if (_disposed ||
            !res.ok ||
            _pendingCreatedProbes[path] != token ||
            state.tabByPath(path) != null) {
          return;
        }

        _userModifiedTabs = true;
        final buffer = _createBuffer(path);
        _buffers[path] = buffer;
        _watchParentOf(path);

        final tab = ExploreTabState(
          id: _allocateTabId(),
          path: path,
          name: exploreBaseName(path),
          loadStatus: ExploreTabLoadStatus.loading,
        );
        state = state.copyWith(
          tabs: [...state.tabs, tab],
          activePath: path,
          mobileShowingEditor: true,
        );
        _applyReadResponse(path, buffer, res);
        unawaited(_persistToStore());
      } finally {
        if (_pendingCreatedProbes[path] == token) {
          _pendingCreatedProbes.remove(path);
        }
      }
    });
  }

  /// Đồng bộ khi cây thư mục đổi tên tệp hoặc thư mục: cập nhật đường dẫn các tab liên quan
  /// và giữ nguyên bộ đệm đang soạn dở.
  void onPathRenamed(String rawFrom, String rawTo) {
    if (_disposed) return;
    final from = normalizeExplorePath(rawFrom);
    final to = normalizeExplorePath(rawTo);
    if (from == to) return;
    _pendingCreatedProbes.removeWhere((p, _) => _isSameOrInside(p, from));

    final remappedPaths = <String, String>{};
    final movingBuffers = <String, _TabBuffer>{};
    for (final tab in state.tabs) {
      if (tab.isDetachedDraft) continue;
      final target = _remapPath(tab.path, from, to);
      if (target == tab.path) continue;
      remappedPaths[tab.path] = target;
      final buffer = _buffers.remove(tab.path)!;
      buffer.invalidatePendingOperations();
      movingBuffers[tab.path] = buffer;
      _unwatchParentOf(tab.path);
    }
    if (remappedPaths.isEmpty) return;

    final targets = remappedPaths.values.toSet();
    final nextTabs = <ExploreTabState>[];
    var nextActive = state.activePath;
    for (final tab in state.tabs) {
      final target = remappedPaths[tab.path];
      if (target != null) {
        _watchParentOf(target);
        if (state.activePath == tab.path) nextActive = target;
        nextTabs.add(
          tab.copyWith(
            path: target,
            name: exploreBaseName(target),
            isSaving: false,
            isReloading: false,
            isDeletedOnServer: false,
            wasRecreatedOnServer: false,
            viewerRevision: tab.viewerRevision + 1,
          ),
        );
      } else if (targets.contains(tab.path)) {
        final buffer = _buffers[tab.path]!;
        _unwatchParentOf(tab.path);
        if (buffer.controller.isDirty || tab.isBusy) {
          final detached = _detachDraft(tab, buffer);
          nextTabs.add(detached);
          if (state.activePath == tab.path) nextActive = detached.path;
        } else {
          _buffers.remove(tab.path);
          buffer.dispose();
        }
      } else {
        nextTabs.add(tab);
      }
    }
    for (final entry in remappedPaths.entries) {
      _buffers[entry.value] = movingBuffers[entry.key]!;
    }

    _userModifiedTabs = true;
    state = state.copyWith(tabs: nextTabs, activePath: nextActive);
    for (final tab in nextTabs) {
      if (targets.contains(tab.path) &&
          tab.loadStatus == ExploreTabLoadStatus.loading) {
        unawaited(_loadTabContent(tab.path, buffer: _buffers[tab.path]!));
      }
    }
    unawaited(_persistToStore());
  }

  ExploreTabState _detachDraft(ExploreTabState tab, _TabBuffer buffer) {
    final key = '${tab.path}$_draftKeySeparator${tab.id}';
    _buffers.remove(tab.path);
    _buffers[key] = buffer;
    buffer.invalidatePendingOperations();
    return tab.copyWith(
      path: key,
      name: '${tab.name} (đã xóa)',
      viewMode: ExploreTabViewMode.edit,
      isDeletedOnServer: true,
      wasRecreatedOnServer: false,
      hasConflict: false,
      isSaving: false,
      isReloading: false,
      clearSaveError: true,
    );
  }

  /// Đồng bộ khi cây thư mục xóa tệp hoặc thư mục: giữ tab lại với trạng thái 'Tệp đã bị xóa'
  /// để người dùng chọn 'Lưu lại thành tệp mới' hoặc đóng.
  /// Nếu tab chưa nạp xong lần đầu (`loading`/`error`) thì chuyển sang trạng thái lỗi 'Đã bị xóa'
  /// rõ ràng, tuyệt đối không đánh dấu `ready` với nội dung rỗng.
  void onPathDeleted(String rawPath) {
    if (_disposed) return;
    final deleted = normalizeExplorePath(rawPath);
    if (deleted.isEmpty) return;
    _pendingCreatedProbes.removeWhere((p, _) => _isSameOrInside(p, deleted));
    var changed = false;
    final nextTabs = <ExploreTabState>[];

    for (final tab in state.tabs) {
      if (!tab.isDetachedDraft && _isSameOrInside(tab.path, deleted)) {
        changed = true;
        _buffers[tab.path]!.invalidatePendingOperations();
        final neverLoaded = tab.loadStatus != ExploreTabLoadStatus.ready;
        nextTabs.add(
          tab.copyWith(
            loadStatus: neverLoaded
                ? ExploreTabLoadStatus.error
                : tab.loadStatus,
            loadError: neverLoaded ? 'Tệp đã bị xóa' : tab.loadError,
            isSaving: false,
            isReloading: false,
            isDeletedOnServer: true,
            wasRecreatedOnServer: false,
            hasConflict: false,
            clearSaveError: true,
            clearInfoNotice: true,
            infoIsWarning: false,
          ),
        );
      } else {
        nextTabs.add(tab);
      }
    }

    if (!changed) return;
    state = state.copyWith(tabs: nextTabs);
  }

  static bool _isSameOrInside(String path, String target) {
    return path == target || path.startsWith('$target/');
  }

  static String _remapPath(String path, String from, String to) {
    if (path == from) return to;
    if (path.startsWith('$from/')) {
      return '$to${path.substring(from.length)}';
    }
    return path;
  }

  static String _mapWriteError(ServerFileOpResult res) {
    switch (res.errorCode.trim().toLowerCase()) {
      case 'timeout':
        return 'Quá thời gian phản hồi từ máy chủ';
      case 'network':
        return res.error.trim().isNotEmpty
            ? res.error.trim()
            : 'Không kết nối được máy chủ';
      case 'permission':
      case 'permission_denied':
      case 'eacces':
        return 'Không có quyền ghi tệp';
      case 'protected':
        return 'Đường dẫn được bảo vệ, không thể ghi';
      case 'too_large':
        return 'Tệp vượt quá giới hạn dung lượng cho phép';
      case 'outside_workspace':
        return 'Đường dẫn nằm ngoài dự án';
      default:
        final msg = res.error.trim();
        return msg.isNotEmpty ? msg : 'Lưu tệp thất bại';
    }
  }

  // ---- Lưu & khôi phục danh sách tab đang mở theo (serverAddress, projectRoot) ----

  Future<void> _hydrateFromStore() async {
    if (_projectRoot.isEmpty) return;
    final serverKey = _resolveServerAddress();
    final raw = await _serializedStoreIo(
      () => LocalConfigStore.readJson(kExploreWorkbenchConfigFile),
    );
    if (_disposed || _hydrated) return;
    _hydrated = true;

    Map<dynamic, dynamic>? entry;
    final servers = raw['servers'];
    if (servers is Map && serverKey.isNotEmpty) {
      final serverProjects = servers[serverKey];
      if (serverProjects is Map && serverProjects[_projectRoot] is Map) {
        entry = serverProjects[_projectRoot] as Map;
      }
    }

    // Đọc ngược khóa cũ theo `projects[projectRoot]` khi chưa có máy chủ nào lưu cho root này.
    if (entry == null) {
      final claimedByAnyServer =
          servers is Map &&
          servers.values.any((v) => v is Map && v.containsKey(_projectRoot));
      final projects = raw['projects'];
      if (!claimedByAnyServer &&
          projects is Map &&
          projects[_projectRoot] is Map) {
        entry = projects[_projectRoot] as Map;
      }
    }
    if (entry == null) return;

    final savedWidth = entry['sidebarWidth'];
    final savedCollapsed = entry['sidebarCollapsed'];
    if (savedWidth is num && savedWidth.isFinite) {
      final clamped = savedWidth.toDouble() < kExploreMinSidebarWidth
          ? kExploreMinSidebarWidth
          : savedWidth.toDouble();
      state = state.copyWith(sidebarWidth: clamped);
    }
    if (savedCollapsed is bool) {
      state = state.copyWith(sidebarCollapsed: savedCollapsed);
    }

    if (_userModifiedTabs || state.tabs.isNotEmpty) return;

    final rawTabs = entry['tabs'];
    if (rawTabs is! List || rawTabs.isEmpty) return;
    final paths = <String>[];
    for (final item in rawTabs) {
      if (item is String && item.isNotEmpty) {
        final norm = normalizeExplorePath(item);
        if (norm.isNotEmpty && !paths.contains(norm)) paths.add(norm);
      }
    }
    if (paths.isEmpty) return;

    final rawActive = entry['active'];
    final activeCandidate = rawActive is String && rawActive.isNotEmpty
        ? normalizeExplorePath(rawActive)
        : paths.first;
    final resolvedActive = paths.contains(activeCandidate)
        ? activeCandidate
        : paths.first;

    final initialTabs = <ExploreTabState>[];
    for (final p in paths) {
      final buf = _createBuffer(p);
      _buffers[p] = buf;
      _watchParentOf(p);
      initialTabs.add(
        ExploreTabState(
          id: _allocateTabId(),
          path: p,
          name: exploreBaseName(p),
          loadStatus: ExploreTabLoadStatus.loading,
        ),
      );
    }

    state = state.copyWith(
      tabs: initialTabs,
      activePath: resolvedActive,
      mobileShowingEditor: false,
    );

    // Tải nội dung tab đang chọn trước, rồi các tab còn lại.
    final activeBuf = _buffers[resolvedActive];
    if (activeBuf != null) {
      unawaited(_loadTabContent(resolvedActive, buffer: activeBuf));
    }
    for (final p in paths) {
      if (p == resolvedActive) continue;
      final buf = _buffers[p];
      if (buf != null) {
        unawaited(_loadTabContent(p, buffer: buf));
      }
    }
  }

  Future<void> _persistToStore() async {
    if (_projectRoot.isEmpty || _disposed) return;
    if (_persistRunning) {
      _persistAgain = true;
      return;
    }
    _persistRunning = true;
    try {
      do {
        _persistAgain = false;
        if (_disposed) return;
        final snapshotServer = _resolveServerAddress();
        final snapshotRoot = _projectRoot;
        final snapshotTabs = state.tabs
            .where((t) => !t.isDetachedDraft)
            .map((t) => t.path)
            .toList(growable: false);
        final snapshotActive = state.activeTab?.isDetachedDraft == true
            ? null
            : state.activePath;
        final snapshotWidth = state.sidebarWidth;
        final snapshotCollapsed = state.sidebarCollapsed;

        await _serializedStoreIo(() async {
          final raw = await LocalConfigStore.readJson(
            kExploreWorkbenchConfigFile,
          );
          final servers = <String, dynamic>{};
          if (raw['servers'] is Map) {
            for (final e in (raw['servers'] as Map).entries) {
              final serverProjects = <String, dynamic>{};
              if (e.value is Map) {
                for (final p in (e.value as Map).entries) {
                  serverProjects['${p.key}'] = p.value;
                }
              }
              servers['${e.key}'] = serverProjects;
            }
          }
          final legacyProjects = <String, dynamic>{};
          if (raw['projects'] is Map) {
            for (final e in (raw['projects'] as Map).entries) {
              legacyProjects['${e.key}'] = e.value;
            }
          }

          final entryData = {
            'tabs': snapshotTabs,
            'active': snapshotActive,
            'sidebarWidth': snapshotWidth,
            'sidebarCollapsed': snapshotCollapsed,
          };
          if (snapshotServer.isNotEmpty) {
            final bucket =
                (servers[snapshotServer] as Map<String, dynamic>?) ??
                <String, dynamic>{};
            bucket[snapshotRoot] = entryData;
            servers[snapshotServer] = bucket;
            legacyProjects.remove(snapshotRoot);
          } else {
            legacyProjects[snapshotRoot] = entryData;
          }

          final payload = <String, dynamic>{'servers': servers};
          if (legacyProjects.isNotEmpty) {
            payload['projects'] = legacyProjects;
          }
          await LocalConfigStore.writeJson(
            kExploreWorkbenchConfigFile,
            payload,
          );
        });
      } while (_persistAgain && !_disposed);
    } finally {
      _persistRunning = false;
    }
  }
}
