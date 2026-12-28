import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_pane.dart';
import 'package:muop_agent/features/explore/presentation/explore_tab_bar.dart';
import 'package:muop_agent/features/explore/presentation/explore_workbench.dart';
import 'package:muop_agent/features/explore/presentation/state/explore_workbench_state.dart';
import 'package:muop_agent/features/projects/presentation/explore_panel_screen.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';

class _FakeExploreRepository implements ExploreRepository {
  final _controller = StreamController<String>.broadcast();
  final List<String> watched = [];
  final List<String> unwatched = [];

  @override
  Stream<String> get changedRooms => _controller.stream;

  @override
  String? roomOf(String path) => 'explore:$path';

  @override
  void watch(String path) => watched.add(path);

  @override
  void unwatch(String path) => unwatched.add(path);

  void emitDirChanged(String dirPath) {
    if (!_controller.isClosed) {
      _controller.add('explore:$dirPath');
    }
  }

  void dispose() => _controller.close();
}

class _StoredFile {
  _StoredFile({
    required this.content,
    this.mtimeMs = 1000,
    int? size,
    this.isBinary = false,
    this.isImage = false,
    this.truncated = false,
  }) : size = size ?? utf8.encode(content).length;

  String content;
  int mtimeMs;
  int size;
  bool isBinary;
  bool isImage;
  bool truncated;
}

class _FakeServerFilesRepository implements ServerFilesRepository {
  _FakeServerFilesRepository({
    required Map<String, List<ServerFileEntry>> initialTree,
    required Map<String, _StoredFile> initialFiles,
  }) : tree = {
         for (final entry in initialTree.entries)
           entry.key: List<ServerFileEntry>.from(entry.value),
       },
       files = Map<String, _StoredFile>.from(initialFiles);

  final Map<String, List<ServerFileEntry>> tree;
  final Map<String, _StoredFile> files;

  final List<String> readCalls = [];
  final List<({String address, String path})> readRequests = [];
  final List<
    ({
      String address,
      String path,
      String content,
      int? expectedMtimeMs,
      bool create,
      bool createOnly,
    })
  >
  writeCalls = [];

  Future<ServerFileReadResponse> Function(String path)? onRead;
  Future<ServerFileReadResponse> Function(String address, String path)?
  onReadWithAddress;
  Future<ServerFileOpResult> Function(
    String path,
    String content,
    int? expectedMtimeMs,
    bool create,
  )?
  onWrite;
  Future<ServerFileOpResult> Function(
    String address,
    String path,
    String content,
    int? expectedMtimeMs,
    bool create,
  )?
  onWriteWithAddress;

  static ServerFileEntry fileEntry(String path, {int size = 120}) {
    return ServerFileEntry(
      name: path.split('/').last,
      path: path,
      isDir: false,
      size: size,
      modifiedAt: DateTime(2026, 1, 1),
    );
  }

  static ServerFileEntry dirEntry(String path) {
    return ServerFileEntry(
      name: path.split('/').last,
      path: path,
      isDir: true,
      size: 0,
      modifiedAt: DateTime(2026, 1, 1),
    );
  }

  String _parentOf(String path) {
    final idx = path.lastIndexOf('/');
    return idx <= 0 ? '/' : path.substring(0, idx);
  }

  @override
  Future<ServerDirListResponse> fetchServerDirectory({
    required String address,
    required String path,
    bool showHidden = false,
  }) async {
    return ServerDirListResponse(
      ok: true,
      currentPath: path,
      parentPath: _parentOf(path),
      entries: List<ServerFileEntry>.from(tree[path] ?? const []),
    );
  }

  @override
  Future<ServerGitStatus> fetchGitStatus({
    required String address,
    required String projectPath,
  }) async {
    return const ServerGitStatus(ok: true, isRepo: false, kinds: {});
  }

  @override
  Future<ServerFileReadResponse> readServerFile({
    required String address,
    required String path,
  }) async {
    readCalls.add(path);
    readRequests.add((address: address, path: path));
    if (onReadWithAddress != null) {
      return onReadWithAddress!(address, path);
    }
    if (onRead != null) {
      return onRead!(path);
    }
    final stored = files[path];
    if (stored == null) {
      return ServerFileReadResponse(
        ok: false,
        path: path,
        name: path.split('/').last,
        size: 0,
        isBinary: false,
        content: '',
        gitDiff: '',
        error: 'Không tìm thấy tệp',
      );
    }
    return ServerFileReadResponse(
      ok: true,
      path: path,
      name: path.split('/').last,
      size: stored.size,
      isBinary: stored.isBinary,
      isImage: stored.isImage,
      content: stored.content,
      gitDiff: '',
      mtimeMs: stored.mtimeMs,
      truncated: stored.truncated,
    );
  }

  @override
  Future<ServerFileOpResult> writeServerFile({
    required String address,
    required String path,
    required String content,
    int? expectedMtimeMs,
    bool create = false,
    bool createOnly = false,
  }) async {
    writeCalls.add((
      address: address,
      path: path,
      content: content,
      expectedMtimeMs: expectedMtimeMs,
      create: create,
      createOnly: createOnly,
    ));
    if (onWriteWithAddress != null) {
      return onWriteWithAddress!(
        address,
        path,
        content,
        expectedMtimeMs,
        create,
      );
    }
    if (onWrite != null) {
      return onWrite!(path, content, expectedMtimeMs, create);
    }
    final existing = files[path];
    if (createOnly && existing != null) {
      return ServerFileOpResult(ok: false, path: path, errorCode: 'exists');
    }
    if (existing == null && !create) {
      return ServerFileOpResult(
        ok: false,
        path: path,
        errorCode: 'not_found',
        error: 'Không tìm thấy tệp',
      );
    }
    if (existing != null &&
        expectedMtimeMs != null &&
        existing.mtimeMs != expectedMtimeMs) {
      return ServerFileOpResult(
        ok: false,
        path: path,
        conflict: true,
        errorCode: 'conflict',
        error: 'Tệp đã đổi trên máy chủ',
      );
    }
    final nextMtime = (existing?.mtimeMs ?? 1000) + 100;
    final nextSize = utf8.encode(content).length;
    files[path] = _StoredFile(
      content: content,
      mtimeMs: nextMtime,
      size: nextSize,
    );
    final parent = _parentOf(path);
    final siblings = tree.putIfAbsent(parent, () => []);
    if (!siblings.any((e) => e.path == path)) {
      siblings.add(fileEntry(path, size: nextSize));
    }
    return ServerFileOpResult(
      ok: true,
      path: path,
      size: nextSize,
      mtimeMs: nextMtime,
    );
  }

  @override
  Future<ServerFileOpResult> createServerPath({
    required String address,
    required String path,
    required bool isDirectory,
  }) async {
    final parent = _parentOf(path);
    final list = tree.putIfAbsent(parent, () => []);
    if (isDirectory) {
      list.add(dirEntry(path));
      tree.putIfAbsent(path, () => []);
    } else {
      list.add(fileEntry(path, size: 0));
      files[path] = _StoredFile(content: '', mtimeMs: 1200, size: 0);
    }
    return ServerFileOpResult(ok: true, path: path);
  }

  @override
  Future<ServerFileOpResult> renameServerPath({
    required String address,
    required String from,
    required String to,
  }) async {
    final parent = _parentOf(from);
    final list = tree[parent];
    if (list != null) {
      final idx = list.indexWhere((e) => e.path == from);
      if (idx >= 0) {
        final old = list[idx];
        list[idx] = old.isDir ? dirEntry(to) : fileEntry(to, size: old.size);
      }
    }
    final moved = files.remove(from);
    if (moved != null) {
      files[to] = moved;
    }
    return ServerFileOpResult(ok: true, path: to);
  }

  @override
  Future<ServerFileOpResult> deleteServerPath({
    required String address,
    required String path,
    bool permanent = false,
  }) async {
    final parent = _parentOf(path);
    tree[parent]?.removeWhere((e) => e.path == path);
    files.remove(path);
    files.removeWhere((k, _) => k.startsWith('$path/'));
    return ServerFileOpResult(ok: true, path: path, trashed: !permanent);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Không dùng ${invocation.memberName}');
}

_FakeServerFilesRepository _buildDefaultRepo() {
  return _FakeServerFilesRepository(
    initialTree: {
      '/ws': [
        _FakeServerFilesRepository.dirEntry('/ws/lib'),
        _FakeServerFilesRepository.fileEntry('/ws/main.dart'),
        _FakeServerFilesRepository.fileEntry('/ws/notes.txt'),
        _FakeServerFilesRepository.fileEntry('/ws/logo.png', size: 2048),
        _FakeServerFilesRepository.fileEntry(
          '/ws/huge.log',
          size: 3 * 1024 * 1024,
        ),
        _FakeServerFilesRepository.fileEntry('/ws/data.bin', size: 512),
      ],
      '/ws/lib': [_FakeServerFilesRepository.fileEntry('/ws/lib/app.dart')],
    },
    initialFiles: {
      '/ws/main.dart': _StoredFile(
        content: 'void main() {\n  print("hello");\n}\n',
        mtimeMs: 1000,
      ),
      '/ws/notes.txt': _StoredFile(
        content: 'line1\r\nline2\r\n',
        mtimeMs: 2000,
      ),
      '/ws/lib/app.dart': _StoredFile(
        content: List.generate(120, (i) => 'final v$i = $i;').join('\n'),
        mtimeMs: 3000,
      ),
      '/ws/logo.png': _StoredFile(
        content: '',
        mtimeMs: 4000,
        size: 2048,
        isBinary: true,
        isImage: true,
      ),
      '/ws/huge.log': _StoredFile(
        content: 'preview...',
        mtimeMs: 5000,
        size: 3 * 1024 * 1024,
        truncated: true,
      ),
      '/ws/data.bin': _StoredFile(
        content: '',
        mtimeMs: 6000,
        size: 512,
        isBinary: true,
      ),
    },
  );
}

const _defaultServerAddress = 'http://127.0.0.1:8787';

ExploreWorkbenchKey _wbKey(
  String projectRoot, {
  String serverAddress = _defaultServerAddress,
}) =>
    ExploreWorkbenchKey(serverAddress: serverAddress, projectRoot: projectRoot);

Widget _wrapWorkbench({
  required ProviderContainer container,
  Size size = const Size(1100, 720),
  String serverAddress = _defaultServerAddress,
  String projectRoot = '/ws',
  bool usePanelScreen = false,
  bool disableAnimations = false,
}) {
  final child = usePanelScreen
      ? ExplorePanelScreen(
          projectRoot: projectRoot,
          projectName: 'muop-agent',
          onDownloadFile: (_) {},
        )
      : Scaffold(
          body: ExploreWorkbench(
            serverAddress: serverAddress,
            projectRoot: projectRoot,
            projectName: 'muop-agent',
            onDownloadFile: (_) {},
          ),
        );

  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: Brightness.dark,
      ),
      home: MediaQuery(
        data: MediaQueryData(size: size, disableAnimations: disableAnimations),
        child: SizedBox(width: size.width, height: size.height, child: child),
      ),
    ),
  );
}

ProviderContainer _createContainer({
  required _FakeServerFilesRepository filesRepo,
  required _FakeExploreRepository exploreRepo,
}) {
  return ProviderContainer(
    overrides: [
      serverAddressProvider.overrideWith(_FixedServerAddressNotifier.new),
      exploreServerFilesRepositoryProvider.overrideWithValue(filesRepo),
      exploreRepositoryProvider.overrideWithValue(exploreRepo),
    ],
  );
}

class _FixedServerAddressNotifier extends ServerAddressNotifier {
  @override
  String build() => 'http://127.0.0.1:8787';
}

void main() {
  late Directory tempConfigDir;

  setUp(() async {
    tempConfigDir = await Directory.systemTemp.createTemp(
      'explore_workbench_test_',
    );
    LocalConfigStore.testDirectoryOverride = tempConfigDir;
  });

  tearDown(() async {
    LocalConfigStore.resetForTest();
    if (await tempConfigDir.exists()) {
      await tempConfigDir.delete(recursive: true);
    }
  });

  ProviderContainer regressionContainer(
    WidgetTester tester,
    _FakeServerFilesRepository filesRepo,
  ) {
    tester.view.physicalSize = const Size(1100, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final exploreRepo = _FakeExploreRepository();
    addTearDown(exploreRepo.dispose);
    final container = _createContainer(
      filesRepo: filesRepo,
      exploreRepo: exploreRepo,
    );
    addTearDown(container.dispose);
    return container;
  }

  const mainPath = '/ws/main.dart';
  const notesPath = '/ws/notes.txt';
  final provider = exploreWorkbenchProvider(_wbKey('/ws'));
  final saveButton = find.byKey(const Key('explore-save-button'));

  testWidgets('Đóng sau Lưu giữ lại phần gõ thêm trong lúc chờ', (
    tester,
  ) async {
    final filesRepo = _buildDefaultRepo();
    final container = regressionContainer(tester, filesRepo);
    final notifier = container.read(provider.notifier);
    await tester.pumpWidget(_wrapWorkbench(container: container));
    await notifier.openFile(mainPath);
    await tester.pumpAndSettle();

    final pendingWrite = Completer<ServerFileOpResult>();
    filesRepo.onWrite = (_, _, _, _) => pendingWrite.future;
    final editor = notifier.controllerFor(mainPath)!;
    editor.text = 'bản gửi';
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('explore-tab-close:$mainPath')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, 'Lưu'),
      ),
    );
    await tester.pump();
    expect(container.read(provider).activeTab!.isSaving, isTrue);
    expect(filesRepo.writeCalls.single.content, 'bản gửi');

    editor.text = 'bản gửi và phần viết thêm';
    final pendingRead = Completer<void>();
    filesRepo.onRead = (path) async {
      await pendingRead.future;
      filesRepo.onRead = null;
      return filesRepo.readServerFile(address: '', path: path);
    };
    filesRepo.files[mainPath] = _StoredFile(content: 'bản gửi', mtimeMs: 1100);
    pendingWrite.complete(
      ServerFileOpResult(
        ok: true,
        mtimeMs: 1100,
        size: filesRepo.files[mainPath]!.size,
      ),
    );
    await tester.pump();
    expect(container.read(provider).activeTab!.isSaving, isTrue);
    editor.text = 'bản gửi và phần viết thêm sau POST';
    pendingRead.complete();
    await tester.pumpAndSettle();

    expect(container.read(provider).activePath, mainPath);
    expect(editor.text, 'bản gửi và phần viết thêm sau POST');
    expect(editor.isDirty, isTrue);
    expect(
      find.text('Bạn đã gõ thêm trong lúc lưu, tab chưa được đóng'),
      findsOneWidget,
    );
  });

  for (final (description, filePath, treePath, renamedPath, notFound) in [
    ('Xóa tệp, GET báo không tìm thấy', mainPath, mainPath, null, true),
    ('Xóa tệp, GET trả bản cũ', mainPath, mainPath, null, false),
    (
      'Xóa thư mục cha, GET trả bản cũ',
      '/ws/lib/app.dart',
      '/ws/lib',
      null,
      false,
    ),
    (
      'Đổi tên tệp, GET trả bản cũ',
      mainPath,
      mainPath,
      '/ws/index.dart',
      false,
    ),
  ]) {
    testWidgets('$description khi đóng tab sau Lưu', (tester) async {
      final filesRepo = _buildDefaultRepo();
      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);
      await tester.pumpWidget(_wrapWorkbench(container: container));
      if (filePath != treePath) {
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(ValueKey('tree-node:$treePath')));
      }
      final treeFile = find.byKey(ValueKey('tree-node:$filePath'));
      await tester.pumpAndSettle();
      await tester.tap(treeFile);
      await tester.pumpAndSettle();

      final originalTab = container.read(provider).activeTab!;
      final editor = notifier.controllerFor(filePath)!..text = 'bản đang soạn';
      final pendingRead = Completer<ServerFileReadResponse>();
      final readCount = filesRepo.readCalls.length;
      filesRepo.onRead = (_) => pendingRead.future;
      await tester.pump();
      await tester.tap(find.byKey(ValueKey('explore-tab-close:$filePath')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, 'Lưu'),
        ),
      );
      await tester.pump();

      expect(filesRepo.writeCalls.single.content, 'bản đang soạn');
      final writtenFile = filesRepo.files[filePath]!;
      expect(writtenFile.content, 'bản đang soạn');
      expect(filesRepo.readCalls.skip(readCount), [filePath]);
      expect(container.read(provider).activeTab!.isSaving, isTrue);

      if (renamedPath == null) {
        // Mở menu của mục trong cây mà không đổi tab đang soạn.
        await tester.tap(
          find.byKey(ValueKey('tree-node:$treePath')),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Xóa'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chuyển vào thùng rác'));
      } else {
        await tester.tap(treeFile);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.f2);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'index.dart');
        await tester.testTextInput.receiveAction(TextInputAction.done);
      }
      await tester.pumpAndSettle();

      final pathAfterMutation = renamedPath ?? filePath;
      expect(filesRepo.files, isNot(contains(filePath)));
      final tabAfterMutation = container.read(provider).activeTab!;
      expect(tabAfterMutation.path, pathAfterMutation);
      expect(tabAfterMutation.isDeletedOnServer, renamedPath == null);
      expect(tabAfterMutation.isBusy, isFalse);

      final oldResponse = ServerFileReadResponse(
        ok: !notFound,
        path: filePath,
        name: originalTab.name,
        size: notFound ? 0 : writtenFile.size,
        isBinary: false,
        content: notFound ? '' : writtenFile.content,
        gitDiff: '',
        mtimeMs: notFound ? 0 : writtenFile.mtimeMs,
        error: notFound ? 'not_found' : '',
      );
      pendingRead.complete(oldResponse);
      await tester.pumpAndSettle();

      final state = container.read(provider);
      expect(state.tabs, [tabAfterMutation]);
      expect(state.activePath, pathAfterMutation);
      expect(state.activeTab!.id, originalTab.id);
      expect(state.activeTab!.mtimeMs, originalTab.mtimeMs);
      expect(state.activeTab!.isBusy, isFalse);
      expect(notifier.controllerFor(pathAfterMutation), same(editor));
      expect(editor.text, 'bản đang soạn');
      expect(editor.isDirty, isTrue);
      expect(
        find.byKey(ValueKey('explore-tab:$pathAfterMutation')),
        findsOneWidget,
      );
      if (renamedPath == null) {
        expect(find.text('Tệp đã bị xóa'), findsOneWidget);
        expect(find.text('Đã bị xóa'), findsOneWidget);
        expect(find.text('Lưu lại thành tệp mới'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('explore-deleted-save-as-new')),
              )
              .onPressed,
          isNotNull,
        );
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const Key('explore-deleted-close')),
              )
              .onPressed,
          isNotNull,
        );
      }
    });
  }

  testWidgets('Đổi tên rồi đổi lại vẫn bỏ qua phản hồi POST của phiên cũ', (
    tester,
  ) async {
    final filesRepo = _buildDefaultRepo();
    final container = regressionContainer(tester, filesRepo);
    final notifier = container.read(provider.notifier);
    await tester.pumpWidget(_wrapWorkbench(container: container));
    await notifier.openFile(mainPath);
    await tester.pumpAndSettle();

    final editor = notifier.controllerFor(mainPath)!..text = 'bản đang soạn';
    final oldWrite = Completer<ServerFileOpResult>();
    final newWrite = Completer<ServerFileOpResult>();
    filesRepo.onWrite = (_, _, _, _) => oldWrite.future;
    final originalSave = notifier.saveTab(mainPath, closeAfterSave: true);
    expect(container.read(provider).activeTab!.isSaving, isTrue);

    const renamedPath = '/ws/index.dart';
    notifier.onPathRenamed(mainPath, renamedPath);
    notifier.onPathRenamed(renamedPath, mainPath);
    expect(container.read(provider).activeTab!.isBusy, isFalse);
    filesRepo.onWrite = (_, _, _, _) => newWrite.future;
    final currentSave = notifier.saveTab(mainPath);
    final currentTab = container.read(provider).activeTab!;
    final readCount = filesRepo.readCalls.length;
    expect(currentTab.isSaving, isTrue);

    oldWrite.complete(
      const ServerFileOpResult(ok: true, mtimeMs: 1100, size: 16),
    );
    await tester.pump();
    expect(await originalSave, isFalse);
    expect(filesRepo.readCalls.length, readCount);
    expect(container.read(provider).activeTab, currentTab);
    expect(editor.isDirty, isTrue);

    filesRepo.files[mainPath] = _StoredFile(
      content: 'bản đang soạn',
      mtimeMs: 1200,
    );
    newWrite.complete(
      ServerFileOpResult(
        ok: true,
        mtimeMs: 1200,
        size: filesRepo.files[mainPath]!.size,
      ),
    );
    await tester.pumpAndSettle();
    expect(await currentSave, isTrue);
    expect(container.read(provider).activeTab!.mtimeMs, 1200);
    expect(container.read(provider).activeTab!.isBusy, isFalse);
    expect(editor.isDirty, isFalse);
  });

  testWidgets('Xóa khi đang tải lại giữ bản nháp và bỏ qua GET cũ', (
    tester,
  ) async {
    final filesRepo = _buildDefaultRepo();
    final container = regressionContainer(tester, filesRepo);
    final notifier = container.read(provider.notifier);
    await tester.pumpWidget(_wrapWorkbench(container: container));
    await notifier.openFile(mainPath);
    await tester.pumpAndSettle();

    final editor = notifier.controllerFor(mainPath)!..text = 'bản đang soạn';
    final oldFile = await filesRepo.readServerFile(address: '', path: mainPath);
    final pendingRead = Completer<ServerFileReadResponse>();
    filesRepo.onRead = (_) => pendingRead.future;
    final reload = notifier.reloadTab(mainPath);
    expect(container.read(provider).activeTab!.isReloading, isTrue);

    final deletion = await filesRepo.deleteServerPath(
      address: '',
      path: mainPath,
    );
    expect(deletion.ok, isTrue);
    notifier.onPathDeleted(mainPath);
    final deletedTab = container.read(provider).activeTab!;
    expect(deletedTab.isBusy, isFalse);
    expect(deletedTab.isDeletedOnServer, isTrue);

    pendingRead.complete(oldFile);
    await reload;
    await tester.pumpAndSettle();
    expect(container.read(provider).activeTab, deletedTab);
    expect(editor.text, 'bản đang soạn');
    expect(editor.isDirty, isTrue);
    expect(find.text('Tệp đã bị xóa'), findsOneWidget);
  });

  testWidgets('Đối soát phát hiện ghi chen và giữ mtime từ lệnh ghi', (
    tester,
  ) async {
    final filesRepo = _buildDefaultRepo();
    final container = regressionContainer(tester, filesRepo);
    final notifier = container.read(provider.notifier);
    await tester.pumpWidget(_wrapWorkbench(container: container));
    await notifier.openFile(mainPath);
    await tester.pumpAndSettle();

    final pendingRead = Completer<void>();
    final editor = notifier.controllerFor(mainPath)!;
    editor.text = 'bản gửi';
    filesRepo.onRead = (path) async {
      await pendingRead.future;
      filesRepo.onRead = null;
      return filesRepo.readServerFile(address: '', path: path);
    };
    final firstSave = notifier.saveTab(mainPath);
    await tester.pump();
    expect(container.read(provider).activeTab!.isSaving, isTrue);
    expect(filesRepo.files[mainPath]!.mtimeMs, 1100);
    filesRepo.files[mainPath] = _StoredFile(
      content: 'bản ngoài',
      mtimeMs: 1300,
    );
    pendingRead.complete();
    await tester.pumpAndSettle();
    expect(await firstSave, isTrue);
    expect(container.read(provider).activeTab!.mtimeMs, 1100);
    expect(find.text('Tệp đã đổi trên máy chủ'), findsOneWidget);

    editor.text = 'bản sửa tiếp';
    await tester.pumpAndSettle();
    await tester.tap(saveButton);
    await tester.pumpAndSettle();
    expect(filesRepo.writeCalls.last.expectedMtimeMs, 1100);
    expect(filesRepo.files[mainPath]!.content, 'bản ngoài');
    expect(find.text('Tệp đã đổi trên máy chủ'), findsOneWidget);
    expect(editor.isDirty, isTrue);
  });

  testWidgets(
    'Khôi phục tệp đã xóa giữ tệp được tạo lại và lưu bản nháp trong Hoàn tác',
    (tester) async {
      final filesRepo = _buildDefaultRepo();
      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);
      await tester.pumpWidget(_wrapWorkbench(container: container));
      await notifier.openFile(mainPath);
      await tester.pumpAndSettle();

      final editor = notifier.controllerFor(mainPath)!;
      editor.text = 'bản nháp trước khi xóa';
      notifier.onPathDeleted(mainPath);
      filesRepo.files[mainPath] = _StoredFile(
        content: 'bản tạo lại',
        mtimeMs: 2100,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('explore-deleted-save-as-new')));
      await tester.pumpAndSettle();

      expect(filesRepo.writeCalls.single.createOnly, isTrue);
      expect(filesRepo.files[mainPath]!.content, 'bản tạo lại');
      expect(editor.text, 'bản nháp trước khi xóa');
      expect(find.text('Tệp đã được tạo lại bên ngoài'), findsOneWidget);
      expect(find.text('Giữ tab, chọn tên khác'), findsOneWidget);

      await tester.tap(find.byKey(const Key('explore-recreated-reload')));
      await tester.pumpAndSettle();
      expect(editor.text, 'bản tạo lại');
      expect(editor.isDirty, isFalse);
      expect(find.text('Tệp đã được tạo lại bên ngoài'), findsNothing);
      editor.undo();
      expect(editor.text, 'bản nháp trước khi xóa');
      expect(editor.isDirty, isTrue);
    },
  );

  for (final dirtyDestination in [true, false]) {
    testWidgets(
      'Đổi tên vào tab đích đã xóa (${dirtyDestination ? 'bẩn' : 'sạch'})',
      (tester) async {
        final filesRepo = _buildDefaultRepo();
        final container = regressionContainer(tester, filesRepo);
        final notifier = container.read(provider.notifier);
        await tester.pumpWidget(_wrapWorkbench(container: container));
        await notifier.openFile(mainPath);
        await notifier.openFile(notesPath);
        await tester.pumpAndSettle();

        final editor = notifier.controllerFor(mainPath)!
          ..text = 'đang sửa tệp nguồn';
        final oldDestination = notifier.controllerFor(notesPath)!;
        if (dirtyDestination) oldDestination.text = 'bản nháp của tệp đích';
        final sourceId = container.read(provider).tabByPath(mainPath)!.id;
        final destinationId = container.read(provider).tabByPath(notesPath)!.id;
        notifier.onPathDeleted(notesPath);
        filesRepo.files[notesPath] = filesRepo.files.remove(mainPath)!;
        notifier.onPathRenamed(mainPath, notesPath);
        await tester.pumpAndSettle();

        final tabs = container.read(provider).tabs;
        expect(tabs.map((t) => t.path).toSet(), hasLength(tabs.length));
        expect(tabs.singleWhere((t) => t.path == notesPath).id, sourceId);
        expect(notifier.controllerFor(notesPath), same(editor));
        expect(editor.text, 'đang sửa tệp nguồn');
        if (!dirtyDestination) {
          expect(tabs, hasLength(1));
          return;
        }

        final draft = tabs.singleWhere((t) => t.id == destinationId);
        expect(draft.isDetachedDraft, isTrue);
        expect(draft.name, 'notes.txt (đã xóa)');
        expect(notifier.controllerFor(draft.path), same(oldDestination));
        expect(oldDestination.text, 'bản nháp của tệp đích');
        expect(find.text('Bản nháp của tệp đã xóa'), findsOneWidget);
        await tester.tap(find.text('Lưu thành tệp mới'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('explore-save-as-name')),
          'notes-draft.txt',
        );
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.widgetWithText(FilledButton, 'Lưu'),
          ),
        );
        await tester.pumpAndSettle();

        expect(filesRepo.writeCalls.single.createOnly, isTrue);
        expect(
          filesRepo.files['/ws/notes-draft.txt']!.content,
          'bản nháp của tệp đích',
        );
        expect(
          notifier.controllerFor('/ws/notes-draft.txt'),
          same(oldDestination),
        );
        expect(notifier.controllerFor(notesPath), same(editor));
      },
    );
  }

  for (final (writeError, matchesSnapshot) in [
    ('timeout', true),
    ('timeout', false),
    ('network', true),
  ]) {
    testWidgets(
      'Lỗi $writeError khi lưu vẫn đọc lại (${matchesSnapshot ? 'trùng' : 'khác'} bản gửi)',
      (tester) async {
        final filesRepo = _buildDefaultRepo();
        final container = regressionContainer(tester, filesRepo);
        final notifier = container.read(provider.notifier);
        await tester.pumpWidget(_wrapWorkbench(container: container));
        await notifier.openFile(mainPath);
        await tester.pumpAndSettle();

        final pendingWrite = Completer<ServerFileOpResult>();
        filesRepo.onWrite = (_, _, _, _) => pendingWrite.future;
        final editor = notifier.controllerFor(mainPath)!..text = 'bản gửi';
        final readCount = filesRepo.readCalls.length;
        final saved = notifier.saveTab(mainPath);
        await tester.pump();
        expect(container.read(provider).activeTab!.isSaving, isTrue);
        if (matchesSnapshot) {
          filesRepo.files[mainPath] = _StoredFile(
            content: 'bản gửi',
            mtimeMs: 1700,
          );
        }
        if (writeError == 'timeout') {
          await tester.pump(kExploreFileOpTimeout);
        } else {
          pendingWrite.complete(
            ServerFileOpResult.networkError(
              path: mainPath,
              error: 'Mất kết nối',
            ),
          );
        }
        await tester.pumpAndSettle();

        final tab = container.read(provider).activeTab!;
        expect(await saved, matchesSnapshot);
        expect(filesRepo.readCalls.skip(readCount), [mainPath]);
        expect(tab.isSaving, isFalse);
        expect(editor.isDirty, !matchesSnapshot);
        if (matchesSnapshot) {
          expect(tab.mtimeMs, 1700);
          expect(find.textContaining('Không lưu được:'), findsNothing);
        } else {
          expect(tab.mtimeMs, 1000);
          expect(
            find.text('Không lưu được: Quá thời gian phản hồi từ máy chủ'),
            findsOneWidget,
          );
          expect(find.byKey(const Key('explore-save-retry')), findsOneWidget);
        }
      },
    );
  }

  testWidgets(
    'Desktop: trạng thái rỗng -> mở file -> sửa -> chấm chưa lưu -> lưu (bận -> sạch) + đối soát GET',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final writeCompleter = Completer<ServerFileOpResult>();
      filesRepo.onWrite = (path, content, expectedMtimeMs, create) {
        return writeCompleter.future;
      };

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // Trạng thái rỗng có chữ hướng dẫn rõ ràng
      expect(
        find.text('Chọn một tệp ở cột bên trái để bắt đầu'),
        findsOneWidget,
      );

      // Mở main.dart từ cây thư mục
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();

      expect(find.byType(CodeEditorPane), findsOneWidget);
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/main.dart')),
        findsOneWidget,
      );
      expect(find.text('Đã lưu'), findsOneWidget);
      expect(find.text('LF'), findsOneWidget);
      expect(find.text('Dart'), findsWidgets);
      expect(exploreRepo.watched, contains('/ws'));

      // Sửa nội dung -> hiện chấm tròn chưa lưu và nhãn 'Chưa lưu'
      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      final ctrl = notifier.controllerFor('/ws/main.dart')!;
      ctrl.text = 'void main() {\n  print("updated");\n}\n';
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('explore-tab-dirty:/ws/main.dart')),
        findsOneWidget,
      );
      expect(find.text('Chưa lưu'), findsOneWidget);

      final readCountBeforeSave = filesRepo.readCalls.length;

      // Bấm Lưu -> ngay lập tức hiện 'Đang lưu…', khóa nút Lưu, vẫn gửi expectedMtimeMs=1000
      await tester.tap(find.byKey(const Key('explore-save-button')));
      await tester.pump();

      expect(find.text('Đang lưu…'), findsWidgets);
      expect(find.byType(ThrottledSpinner), findsWidgets);
      final saveBtn = tester.widget<FilledButton>(
        find.byKey(const Key('explore-save-button')),
      );
      expect(saveBtn.onPressed, isNull);
      expect(filesRepo.writeCalls.length, 1);
      expect(filesRepo.writeCalls.single.expectedMtimeMs, 1000);
      expect(
        filesRepo.writeCalls.single.content,
        'void main() {\n  print("updated");\n}\n',
      );
      // Chưa markSaved trước khi server xác nhận
      expect(ctrl.isDirty, isTrue);

      // Server trả ok -> cập nhật kho giả + hoàn tất completer
      final newContent = filesRepo.writeCalls.single.content;
      final newSize = utf8.encode(newContent).length;
      filesRepo.files['/ws/main.dart'] = _StoredFile(
        content: newContent,
        mtimeMs: 1100,
        size: newSize,
      );
      writeCompleter.complete(
        ServerFileOpResult(
          ok: true,
          path: '/ws/main.dart',
          size: newSize,
          mtimeMs: 1100,
        ),
      );
      await tester.pumpAndSettle();

      // Sạch, mtime cập nhật, đã đối soát bằng GET readServerFile
      expect(ctrl.isDirty, isFalse);
      expect(
        find.byKey(const ValueKey('explore-tab-dirty:/ws/main.dart')),
        findsNothing,
      );
      expect(find.text('Đã lưu'), findsOneWidget);
      expect(filesRepo.readCalls.length, greaterThan(readCountBeforeSave));
      expect(
        container
            .read(exploreWorkbenchProvider(_wbKey('/ws')))
            .activeTab!
            .mtimeMs,
        1100,
      );
    },
  );

  testWidgets(
    'Lưu lỗi không bị kẹt trạng thái bận, hiện banner tại chỗ và Thử lại thành công',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      var failNext = true;
      filesRepo.onWrite = (path, content, expectedMtimeMs, create) async {
        if (failNext) {
          failNext = false;
          return const ServerFileOpResult(
            ok: false,
            errorCode: 'permission',
            error: 'Không có quyền ghi tệp',
          );
        }
        final size = utf8.encode(content).length;
        filesRepo.files[path] = _StoredFile(
          content: content,
          mtimeMs: 1500,
          size: size,
        );
        return ServerFileOpResult(
          ok: true,
          path: path,
          size: size,
          mtimeMs: 1500,
        );
      };

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();

      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      notifier.controllerFor('/ws/main.dart')!.text = 'edited';
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('explore-save-button')));
      await tester.pumpAndSettle();

      // Tắt bận, vẫn dirty, hiện banner lỗi tại chỗ kèm nút Thử lại
      expect(
        find.textContaining('Không lưu được: Không có quyền ghi tệp'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('explore-save-retry')), findsOneWidget);
      expect(
        container
            .read(exploreWorkbenchProvider(_wbKey('/ws')))
            .activeTab!
            .isSaving,
        isFalse,
      );
      expect(
        container
            .read(exploreWorkbenchProvider(_wbKey('/ws')))
            .activeTab!
            .isDirty,
        isTrue,
      );

      // Bấm Thử lại -> lưu thành công và ẩn banner lỗi
      await tester.tap(find.byKey(const Key('explore-save-retry')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Không lưu được:'), findsNothing);
      expect(
        container
            .read(exploreWorkbenchProvider(_wbKey('/ws')))
            .activeTab!
            .isDirty,
        isFalse,
      );
      expect(find.text('Đã lưu'), findsOneWidget);
    },
  );

  testWidgets(
    'Conflict (conflict:true và explore:update): hiện banner, Tải lại bản máy chủ / Ghi đè / Xem thay đổi',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // Mở main.dart (mtime=1000)
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();

      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      final ctrl = notifier.controllerFor('/ws/main.dart')!;

      // Trường hợp 1: tab sạch nhận explore:update -> tự tải lại bản mới kèm thông báo nhỏ
      filesRepo.files['/ws/main.dart'] = _StoredFile(
        content: 'server v2',
        mtimeMs: 1200,
      );
      exploreRepo.emitDirChanged('/ws');
      await tester.pumpAndSettle();

      expect(ctrl.text, 'server v2');
      expect(
        find.text('Tệp đã được cập nhật theo bản mới trên máy chủ'),
        findsOneWidget,
      );

      // Trường hợp 2: tab đang chưa lưu -> lưu gặp conflict:true -> hiện banner xung đột
      ctrl.text = 'local draft';
      await tester.pumpAndSettle();
      filesRepo.files['/ws/main.dart'] = _StoredFile(
        content: 'server v3',
        mtimeMs: 1300,
      );

      await tester.tap(find.byKey(const Key('explore-save-button')));
      await tester.pumpAndSettle();

      expect(find.text('Tệp đã đổi trên máy chủ'), findsOneWidget);
      expect(find.byKey(const Key('explore-conflict-reload')), findsOneWidget);
      expect(
        find.byKey(const Key('explore-conflict-overwrite')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('explore-conflict-diff')), findsOneWidget);

      // Bấm 'Tải lại bản máy chủ' -> nạp 'server v3' và xóa banner xung đột
      await tester.tap(find.byKey(const Key('explore-conflict-reload')));
      await tester.pumpAndSettle();

      expect(ctrl.text, 'server v3');
      expect(ctrl.isDirty, isFalse);
      expect(find.text('Tệp đã đổi trên máy chủ'), findsNothing);

      // Trường hợp 3: sửa tiếp rồi explore:update báo server đổi -> banner xung đột -> bấm 'Ghi đè'
      ctrl.text = 'local overwrite';
      await tester.pumpAndSettle();
      filesRepo.files['/ws/main.dart'] = _StoredFile(
        content: 'server v4',
        mtimeMs: 1400,
      );
      exploreRepo.emitDirChanged('/ws');
      await tester.pumpAndSettle();

      expect(find.text('Tệp đã đổi trên máy chủ'), findsOneWidget);

      await tester.tap(find.byKey(const Key('explore-conflict-overwrite')));
      await tester.pumpAndSettle();

      // Ghi đè gửi writeServerFile không có expectedMtimeMs
      expect(filesRepo.writeCalls.last.expectedMtimeMs, isNull);
      expect(filesRepo.writeCalls.last.content, 'local overwrite');
      expect(find.text('Tệp đã đổi trên máy chủ'), findsNothing);
      expect(ctrl.isDirty, isFalse);
    },
  );

  testWidgets(
    'Đóng tab chưa lưu hỏi xác nhận (Hủy / Không lưu / Lưu); chuột giữa đóng tab sạch',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // Mở 2 tệp
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/notes.txt')));
      await tester.pumpAndSettle();

      // Chuột giữa đóng tab sạch notes.txt ngay lập tức (không hộp thoại)
      final notesTab = find.byKey(const ValueKey('explore-tab:/ws/notes.txt'));
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await gesture.addPointer(location: tester.getCenter(notesTab));
      await gesture.down(tester.getCenter(notesTab));
      await gesture.up();
      await gesture.removePointer();
      await tester.pumpAndSettle();

      expect(notesTab, findsNothing);

      // Làm dirty main.dart
      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      notifier.controllerFor('/ws/main.dart')!.text = 'unsaved edits';
      await tester.pumpAndSettle();

      // Bấm nút X -> hiện hộp thoại Lưu / Không lưu / Hủy
      await tester.tap(
        find.byKey(const ValueKey('explore-tab-close:/ws/main.dart')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Lưu thay đổi trước khi đóng?'), findsOneWidget);
      expect(find.text('Hủy'), findsOneWidget);
      expect(find.text('Không lưu'), findsOneWidget);
      expect(find.text('Lưu'), findsWidgets);

      // Chọn Hủy -> giữ nguyên tab và nội dung
      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/main.dart')),
        findsOneWidget,
      );
      expect(notifier.controllerFor('/ws/main.dart')!.text, 'unsaved edits');

      // Đóng lần nữa -> chọn Không lưu -> đóng tab và unwatch
      await tester.tap(
        find.byKey(const ValueKey('explore-tab-close:/ws/main.dart')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Không lưu'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('explore-tab:/ws/main.dart')),
        findsNothing,
      );
      expect(exploreRepo.unwatched, contains('/ws'));
    },
  );

  testWidgets(
    'Đổi tên cập nhật đường dẫn tab (giữ bản đang soạn), xóa hiện "Tệp đã bị xóa" có Lưu lại thành tệp mới',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // Mở /ws/lib/app.dart
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/lib')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('tree-node:/ws/lib/app.dart')),
      );
      await tester.pumpAndSettle();

      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      notifier.controllerFor('/ws/lib/app.dart')!.text = 'draft before rename';
      await tester.pumpAndSettle();

      // Đổi tên thư mục cha /ws/lib -> /ws/src: cập nhật tab và giữ nguyên bản nháp
      notifier.onPathRenamed('/ws/lib', '/ws/src');
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('explore-tab:/ws/src/app.dart')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/lib/app.dart')),
        findsNothing,
      );
      expect(
        notifier.controllerFor('/ws/src/app.dart')!.text,
        'draft before rename',
      );
      expect(notifier.controllerFor('/ws/src/app.dart')!.isDirty, isTrue);

      // Xóa thư mục /ws/src -> tab bên trong hiện trạng thái 'Tệp đã bị xóa'
      filesRepo.files.remove('/ws/src/app.dart');
      notifier.onPathDeleted('/ws/src');
      await tester.pumpAndSettle();

      expect(find.text('Tệp đã bị xóa'), findsOneWidget);
      expect(
        find.byKey(const Key('explore-deleted-save-as-new')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('explore-deleted-close')), findsOneWidget);

      // Bấm 'Lưu lại thành tệp mới' -> gửi writeServerFile(create: true) và hết trạng thái đã xóa
      await tester.tap(find.byKey(const Key('explore-deleted-save-as-new')));
      await tester.pumpAndSettle();

      expect(filesRepo.writeCalls.last.create, isTrue);
      expect(filesRepo.writeCalls.last.path, '/ws/src/app.dart');
      expect(filesRepo.writeCalls.last.content, 'draft before rename');
      expect(find.text('Tệp đã bị xóa'), findsNothing);
      expect(notifier.controllerFor('/ws/src/app.dart')!.isDirty, isFalse);
    },
  );

  testWidgets(
    'File ảnh, nhị phân và file lớn/truncated (>2MB) tự dùng FileDiffAndContentPane chỉ xem',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // 1. Ảnh (.png)
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/logo.png')));
      await tester.pumpAndSettle();
      expect(find.text('Tệp này chỉ xem được'), findsWidgets);
      expect(find.byType(FileDiffAndContentPane), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsNothing);

      // 2. File lớn > 2MB / truncated
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/huge.log')));
      await tester.pumpAndSettle();
      expect(find.text('Tệp này chỉ xem được'), findsWidgets);
      expect(find.byType(FileDiffAndContentPane), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsNothing);

      // 3. File nhị phân
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/data.bin')));
      await tester.pumpAndSettle();
      expect(find.text('Tệp này chỉ xem được'), findsWidgets);
      expect(find.byType(FileDiffAndContentPane), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsNothing);

      // 4. File thường chuyển chế độ sang Xem (LSP) và Thay đổi -> tái sử dụng FileDiffAndContentPane
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();
      expect(find.byType(CodeEditorPane), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('explore-mode:viewLsp')));
      await tester.pumpAndSettle();
      expect(find.byType(FileDiffAndContentPane), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsNothing);

      await tester.tap(find.byKey(const ValueKey('explore-mode:diff')));
      await tester.pumpAndSettle();
      expect(find.byType(FileDiffAndContentPane), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('explore-mode:edit')));
      await tester.pumpAndSettle();
      expect(find.byType(CodeEditorPane), findsOneWidget);
    },
  );

  testWidgets(
    'Bố cục mobile (<720px): cây toàn màn hình, không thanh tab, chạm tệp mở màn soạn thảo có nút quay lại',
    (tester) async {
      tester.view.physicalSize = const Size(420, 760);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapWorkbench(container: container, size: const Size(420, 760)),
      );
      await tester.pumpAndSettle();

      // Ban đầu hiện cây toàn màn hình, không có thanh tab
      expect(find.byType(ProjectTreeExplorer), findsOneWidget);
      expect(find.byType(ExploreTabBar), findsNothing);

      // Chạm tệp -> mở màn soạn thảo toàn màn hình có nút quay lại, vẫn không có thanh tab
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();

      expect(find.byType(ExploreTabBar), findsNothing);
      expect(find.byKey(const Key('explore-mobile-back')), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsOneWidget);
      expect(find.byType(ProjectTreeExplorer), findsNothing);

      // Bấm quay lại -> trở về cây toàn màn hình
      await tester.tap(find.byKey(const Key('explore-mobile-back')));
      await tester.pumpAndSettle();

      expect(find.byType(ProjectTreeExplorer), findsOneWidget);
      expect(find.byType(CodeEditorPane), findsNothing);
    },
  );

  testWidgets(
    'Bản đang soạn dở, lịch sử hoàn tác và vị trí cuộn còn nguyên sau khi đổi tab và sau khi unmount/mount lại',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapWorkbench(container: container, usePanelScreen: true),
      );
      await tester.pumpAndSettle();

      // Mở 2 tệp: /ws/lib/app.dart (nhiều dòng để cuộn) và /ws/main.dart
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/lib')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('tree-node:/ws/lib/app.dart')),
      );
      await tester.pumpAndSettle();

      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      final appCtrl = notifier.controllerFor('/ws/lib/app.dart')!;
      appCtrl.text = '${appCtrl.text}\n// draft line';
      await tester.pumpAndSettle();

      // Cuộn xuống trong app.dart
      final vScroller = appCtrl.scrollController.verticalScroller;
      expect(vScroller.hasClients, isTrue);
      vScroller.jumpTo(180);
      await tester.pumpAndSettle();
      expect(vScroller.offset, closeTo(180, 1));

      // Mở tab thứ 2 và quay lại tab thứ 1 -> giữ nguyên undo & vị trí cuộn
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('explore-tab:/ws/lib/app.dart')),
      );
      await tester.pumpAndSettle();

      expect(appCtrl.text, endsWith('// draft line'));
      expect(appCtrl.canUndo, isTrue);
      expect(appCtrl.scrollController.verticalScroller.offset, closeTo(180, 2));

      // Giả lập chuyển sang công cụ khác (unmount ExplorePanelScreen) rồi quay lại Explore
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: Scaffold(body: Text('Công cụ khác'))),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Công cụ khác'), findsOneWidget);

      // Mount lại ExplorePanelScreen
      await tester.pumpWidget(
        _wrapWorkbench(container: container, usePanelScreen: true),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('explore-tab:/ws/lib/app.dart')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/main.dart')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-tab-dirty:/ws/lib/app.dart')),
        findsOneWidget,
      );
      expect(appCtrl.text, endsWith('// draft line'));
      expect(appCtrl.canUndo, isTrue);
      expect(appCtrl.scrollController.verticalScroller.offset, closeTo(180, 2));

      // Hoàn tác vẫn hoạt động sau khi mount lại
      appCtrl.undo();
      await tester.pumpAndSettle();
      expect(appCtrl.isDirty, isFalse);
    },
  );

  testWidgets(
    'Phím tắt Ctrl+B ẩn/hiện cột cây, kéo & nhấp đúp thanh chia về 260px, khôi phục danh sách tab qua LocalConfigStore',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container1 = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );

      await tester.pumpWidget(_wrapWorkbench(container: container1));
      await tester.pumpAndSettle();

      // Mặc định rộng 260px
      expect(
        tester.getSize(find.byKey(const Key('explore-sidebar-pane'))).width,
        closeTo(260, 1),
      );

      // Kéo thanh chia sang phải 80px (trừ kTouchSlop nên tăng ~60px -> > 300px)
      final divider = find.byKey(const Key('explore-workbench-divider'));
      await tester.drag(divider, const Offset(80, 0));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const Key('explore-sidebar-pane'))).width,
        greaterThan(300),
      );

      // Nhấp đúp thanh chia -> về mặc định 260px
      final center = tester.getCenter(divider);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const Key('explore-sidebar-pane'))).width,
        closeTo(260, 1),
      );

      // Mở 2 tệp và chỉnh sửa chưa lưu (chỉ lưu danh sách đường dẫn tab, không lưu nội dung chưa lưu)
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/notes.txt')));
      await tester.pumpAndSettle();
      container1
              .read(exploreWorkbenchProvider(_wbKey('/ws')).notifier)
              .controllerFor('/ws/notes.txt')!
              .text =
          'unsaved-only-in-memory';
      await tester.pumpAndSettle();

      // Phím tắt Ctrl+B thu gọn và mở lại cột cây
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('explore-sidebar-pane')), findsNothing);
      expect(
        find.byKey(const Key('explore-expand-sidebar-button')),
        findsOneWidget,
      );

      // Nhấn nút mở lại cột cây
      await tester.tap(find.byKey(const Key('explore-expand-sidebar-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('explore-sidebar-pane')), findsOneWidget);

      // Đợi các bước I/O thật của LocalConfigStore hoàn tất xen kẽ với vòng pump FakeAsync
      Future<void> waitUntil(bool Function() predicate) async {
        for (var i = 0; i < 40 && !predicate(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      final notifier1 = container1.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      await waitUntil(() => !notifier1.isPersisting);
      await tester.pumpWidget(const SizedBox.shrink());
      container1.dispose();

      final container2 = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container2.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container2));
      final notifier2 = container2.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      await waitUntil(() => notifier2.isHydrated);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('explore-tab:/ws/main.dart')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/notes.txt')),
        findsOneWidget,
      );
      final restoredState = container2.read(
        exploreWorkbenchProvider(_wbKey('/ws')),
      );
      expect(restoredState.activePath, '/ws/notes.txt');
      expect(
        container2
            .read(exploreWorkbenchProvider(_wbKey('/ws')).notifier)
            .controllerFor('/ws/notes.txt')!
            .text,
        'line1\nline2\n',
      );
    },
  );

  testWidgets(
    'Trạng thái đang tải/lỗi mở tệp có Thử lại, tạo tệp mới mở tab và Ctrl+Tab/Ctrl+S hoạt động',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final pendingRead = Completer<ServerFileReadResponse>();
      var failFirst = true;
      filesRepo.onRead = (path) async {
        if (path == '/ws/main.dart' && failFirst) {
          failFirst = false;
          return pendingRead.future;
        }
        final stored = filesRepo.files[path];
        if (stored == null) {
          return ServerFileReadResponse(
            ok: false,
            path: path,
            name: path.split('/').last,
            size: 0,
            isBinary: false,
            content: '',
            gitDiff: '',
            error: 'Không tìm thấy tệp',
          );
        }
        return ServerFileReadResponse(
          ok: true,
          path: path,
          name: path.split('/').last,
          size: stored.size,
          isBinary: stored.isBinary,
          isImage: stored.isImage,
          content: stored.content,
          gitDiff: '',
          mtimeMs: stored.mtimeMs,
          truncated: stored.truncated,
        );
      };

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      // Đang mở tệp -> hiện 'Đang mở tệp…'
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pump();
      expect(find.text('Đang mở tệp…'), findsOneWidget);

      // Lỗi đọc -> hiện thông báo lỗi và nút 'Thử lại'
      pendingRead.complete(
        const ServerFileReadResponse(
          ok: false,
          path: '/ws/main.dart',
          name: 'main.dart',
          size: 0,
          isBinary: false,
          content: '',
          gitDiff: '',
          error: 'Mất kết nối máy chủ',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Mất kết nối máy chủ'), findsOneWidget);
      expect(find.text('Thử lại'), findsOneWidget);

      // Bấm Thử lại -> nạp thành công
      await tester.tap(find.text('Thử lại'));
      await tester.pumpAndSettle();
      expect(find.byType(CodeEditorPane), findsOneWidget);

      // Tạo tệp mới từ cây -> mở tab mới; tạo thư mục không mở tab
      final notifier = container.read(
        exploreWorkbenchProvider(_wbKey('/ws')).notifier,
      );
      await filesRepo.createServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/fresh.dart',
        isDirectory: false,
      );
      notifier.onPathCreated('/ws/fresh.dart');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/fresh.dart')),
        findsOneWidget,
      );

      await filesRepo.createServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/empty_dir',
        isDirectory: true,
      );
      notifier.onPathCreated('/ws/empty_dir');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('explore-tab:/ws/empty_dir')),
        findsNothing,
      );

      // Sửa fresh.dart rồi dùng Ctrl+S để lưu
      notifier.controllerFor('/ws/fresh.dart')!.text = 'const a = 1;\n';
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();

      expect(notifier.controllerFor('/ws/fresh.dart')!.isDirty, isFalse);
      expect(filesRepo.files['/ws/fresh.dart']!.content, 'const a = 1;\n');

      // Ctrl+Tab chuyển sang tab kế tiếp (/ws/main.dart)
      expect(
        container.read(exploreWorkbenchProvider(_wbKey('/ws'))).activePath,
        '/ws/fresh.dart',
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        container.read(exploreWorkbenchProvider(_wbKey('/ws'))).activePath,
        '/ws/main.dart',
      );
    },
  );

  testWidgets(
    'B7: gõ thêm trong lúc GET reload đang chờ -> không mất chữ/undo, chuyển conflict; bấm Tải lại trên banner mới ghi đè và giữ undo',
    (tester) async {
      final filesRepo = _buildDefaultRepo();
      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);
      await tester.pumpWidget(_wrapWorkbench(container: container));
      await notifier.openFile(mainPath);
      await tester.pumpAndSettle();

      final editor = notifier.controllerFor(mainPath)!;
      editor.text = 'ban-1';
      await tester.pumpAndSettle();

      final pendingReload = Completer<ServerFileReadResponse>();
      filesRepo.onRead = (_) => pendingReload.future;
      final reloadFuture = notifier.reloadTab(mainPath);
      await tester.pump();
      expect(container.read(provider).activeTab!.isReloading, isTrue);

      // Người dùng gõ thêm trong lúc GET reload đang bay
      editor.text = 'ban-1 + go-them';
      await tester.pump();

      pendingReload.complete(
        const ServerFileReadResponse(
          ok: true,
          path: mainPath,
          name: 'main.dart',
          size: 16,
          isBinary: false,
          content: 'server-ban-moi',
          gitDiff: '',
          mtimeMs: 2500,
        ),
      );
      await reloadFuture;
      await tester.pumpAndSettle();

      // KHÔNG ghi đè nội dung đang gõ; giữ nguyên lịch sử hoàn tác; bật banner conflict
      final conflictTab = container.read(provider).activeTab!;
      expect(conflictTab.isReloading, isFalse);
      expect(conflictTab.hasConflict, isTrue);
      expect(editor.text, 'ban-1 + go-them');
      expect(editor.isDirty, isTrue);
      expect(editor.canUndo, isTrue);
      expect(find.text('Tệp đã đổi trên máy chủ'), findsOneWidget);
      expect(find.byKey(const Key('explore-conflict-reload')), findsOneWidget);
      expect(
        find.byKey(const Key('explore-conflict-overwrite')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('explore-conflict-diff')), findsOneWidget);

      // Lịch sử undo vẫn nguyên vẹn (undo về ban-1 rồi redo lại ban-1 + go-them)
      editor.undo();
      expect(editor.text, 'ban-1');
      editor.redo();
      expect(editor.text, 'ban-1 + go-them');

      // Người dùng chủ động bấm 'Tải lại bản máy chủ' trên banner (không gõ thêm trong lúc GET)
      filesRepo.onRead = null;
      filesRepo.files[mainPath] = _StoredFile(
        content: 'server-ban-moi',
        mtimeMs: 2500,
      );
      await tester.tap(find.byKey(const Key('explore-conflict-reload')));
      await tester.pumpAndSettle();

      expect(editor.text, 'server-ban-moi');
      expect(editor.isDirty, isFalse);
      expect(container.read(provider).activeTab!.hasConflict, isFalse);
      expect(find.text('Tệp đã đổi trên máy chủ'), findsNothing);

      // Bản trước đó vẫn nằm trong undo (Hoàn tác lấy lại bản nháp)
      expect(editor.canUndo, isTrue);
      editor.undo();
      expect(editor.text, 'ban-1 + go-them');
      expect(editor.isDirty, isTrue);
    },
  );

  testWidgets(
    'B8: hai serverAddress cùng projectRoot có state độc lập, thao tác cố định server lúc bắt đầu và cô lập lưu trữ (có đọc ngược khóa cũ)',
    (tester) async {
      const serverA = 'http://server-a:8787';
      const serverB = 'http://server-b:8787';
      final filesRepo = _buildDefaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final container = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container.dispose);

      final providerA = exploreWorkbenchProvider(
        _wbKey('/ws', serverAddress: serverA),
      );
      final providerB = exploreWorkbenchProvider(
        _wbKey('/ws', serverAddress: serverB),
      );
      final notifierA = container.read(providerA.notifier);
      final notifierB = container.read(providerB.notifier);

      await notifierA.openFile(mainPath);
      await notifierB.openFile(notesPath);

      // State hai máy chủ hoàn toàn độc lập dù cùng projectRoot = /ws
      expect(container.read(providerA).tabs.map((t) => t.path), [mainPath]);
      expect(container.read(providerB).tabs.map((t) => t.path), [notesPath]);

      final editorA = notifierA.controllerFor(mainPath)!;
      editorA.text = 'ban-nhap-may-A';
      expect(notifierB.controllerFor(mainPath), isNull);

      // Cố định serverAddress lúc bắt đầu thao tác lưu (cả POST ghi và GET đối soát)
      final pendingWrite = Completer<ServerFileOpResult>();
      final pendingVerify = Completer<ServerFileReadResponse>();
      filesRepo.onWriteWithAddress = (addr, path, content, _, _) {
        return pendingWrite.future;
      };
      filesRepo.onReadWithAddress = (addr, path) {
        return pendingVerify.future;
      };

      final readCountBefore = filesRepo.readRequests.length;
      final saveFuture = notifierA.saveTab(mainPath);

      // Đổi serverAddressProvider toàn cục sang server B trong lúc lưu của A đang bay
      container.read(serverAddressProvider.notifier).change(serverB);
      notifierA.configure(serverAddress: serverB);

      pendingWrite.complete(
        ServerFileOpResult(
          ok: true,
          path: mainPath,
          size: utf8.encode('ban-nhap-may-A').length,
          mtimeMs: 1900,
        ),
      );
      await tester.pump();
      pendingVerify.complete(
        ServerFileReadResponse(
          ok: true,
          path: mainPath,
          name: 'main.dart',
          size: utf8.encode('ban-nhap-may-A').length,
          isBinary: false,
          content: 'ban-nhap-may-A',
          gitDiff: '',
          mtimeMs: 1900,
        ),
      );
      expect(await saveFuture, isTrue);

      // Cả lệnh ghi và lệnh đọc đối soát đều đi đúng tới server A, không nhầm sang server B
      expect(filesRepo.writeCalls.last.address, serverA);
      final verifyReqs = filesRepo.readRequests.skip(readCountBefore).toList();
      expect(verifyReqs, hasLength(1));
      expect(verifyReqs.single.address, serverA);
      expect(verifyReqs.single.path, mainPath);

      // Lưu trữ trong LocalConfigStore tách riêng theo serverAddress
      Future<void> waitUntil(bool Function() predicate) async {
        for (var i = 0; i < 40 && !predicate(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
      }

      filesRepo.onWriteWithAddress = null;
      filesRepo.onReadWithAddress = null;
      await waitUntil(() => !notifierA.isPersisting && !notifierB.isPersisting);

      final container2 = _createContainer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
      );
      addTearDown(container2.dispose);
      final restoredA = container2.read(providerA.notifier);
      final restoredB = container2.read(providerB.notifier);
      final restoredC = container2.read(
        exploreWorkbenchProvider(
          _wbKey('/ws', serverAddress: 'http://server-c:8787'),
        ).notifier,
      );
      await waitUntil(
        () =>
            restoredA.isHydrated &&
            restoredB.isHydrated &&
            restoredC.isHydrated,
      );
      await tester.pumpAndSettle();

      expect(container2.read(providerA).tabs.map((t) => t.path), [mainPath]);
      expect(container2.read(providerB).tabs.map((t) => t.path), [notesPath]);
      expect(
        container2
            .read(
              exploreWorkbenchProvider(
                _wbKey('/ws', serverAddress: 'http://server-c:8787'),
              ),
            )
            .tabs,
        isEmpty,
      );

      // Tương thích ngược: vẫn đọc được khóa legacy `projects[projectRoot]` khi chưa có `servers`
      await tester.runAsync(
        () => LocalConfigStore.writeJson(kExploreWorkbenchConfigFile, {
          'projects': {
            '/legacy-ws': {
              'tabs': ['/legacy-ws/old.dart'],
              'active': '/legacy-ws/old.dart',
            },
          },
        }),
      );
      final legacyProvider = exploreWorkbenchProvider(
        _wbKey('/legacy-ws', serverAddress: serverA),
      );
      final legacyNotifier = container2.read(legacyProvider.notifier);
      await waitUntil(() => legacyNotifier.isHydrated);
      expect(container2.read(legacyProvider).tabs.map((t) => t.path), [
        '/legacy-ws/old.dart',
      ]);
    },
  );

  testWidgets(
    'S3: xóa tệp khi đang mở lần đầu không tạo tab ready rỗng, chuyển sang trạng thái Đã bị xóa rõ ràng',
    (tester) async {
      final filesRepo = _buildDefaultRepo();
      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);

      final pendingInitialRead = Completer<ServerFileReadResponse>();
      filesRepo.onRead = (_) => pendingInitialRead.future;

      await tester.pumpWidget(_wrapWorkbench(container: container));
      await tester.pumpAndSettle();

      final openFuture = notifier.openFile(mainPath);
      await tester.pump();
      expect(
        container.read(provider).activeTab!.loadStatus,
        ExploreTabLoadStatus.loading,
      );

      // Tệp bị xóa trước khi GET mở tệp lần đầu trả về
      filesRepo.files.remove(mainPath);
      notifier.onPathDeleted(mainPath);
      await tester.pumpAndSettle();

      final tab = container.read(provider).activeTab!;
      expect(tab.loadStatus, isNot(ExploreTabLoadStatus.ready));
      expect(tab.loadStatus, ExploreTabLoadStatus.error);
      expect(tab.isDeletedOnServer, isTrue);
      expect(tab.canEdit, isFalse);
      expect(find.byType(CodeEditorPane), findsNothing);
      expect(find.text('Tệp đã bị xóa'), findsOneWidget);
      expect(find.text('Đã bị xóa'), findsOneWidget);
      expect(
        find.byKey(const Key('explore-deleted-save-as-new')),
        findsNothing,
      );
      expect(find.byKey(const Key('explore-deleted-close')), findsOneWidget);

      // Phản hồi GET cũ về muộn bị bỏ qua, không lật tab sang ready
      pendingInitialRead.complete(
        const ServerFileReadResponse(
          ok: true,
          path: mainPath,
          name: 'main.dart',
          size: 10,
          isBinary: false,
          content: 'stale content',
          gitDiff: '',
          mtimeMs: 1000,
        ),
      );
      await openFuture;
      await tester.pumpAndSettle();

      final afterLateRead = container.read(provider).activeTab!;
      expect(afterLateRead.loadStatus, ExploreTabLoadStatus.error);
      expect(afterLateRead.isDeletedOnServer, isTrue);
      expect(find.byType(CodeEditorPane), findsNothing);
    },
  );

  testWidgets(
    'S4: chuẩn hóa đường dẫn chỉ bỏ / thừa, không trim khoảng trắng nên tên có dấu cách cuối không trùng',
    (tester) async {
      expect(normalizeExplorePath('/ws/note.txt '), '/ws/note.txt ');
      expect(normalizeExplorePath('/ws/note.txt /'), '/ws/note.txt ');
      expect(normalizeExplorePath('/ws//note.txt///'), '/ws/note.txt');
      expect(normalizeExplorePath('/'), '/');
      expect(normalizeExplorePath('///'), '/');

      final filesRepo = _buildDefaultRepo();
      const plainPath = '/ws/spaced.txt';
      const trailingSpacePath = '/ws/spaced.txt ';
      filesRepo.files[plainPath] = _StoredFile(content: 'khong-cach');
      filesRepo.files[trailingSpacePath] = _StoredFile(content: 'co-cach-cuoi');

      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);

      await notifier.openFile(plainPath);
      await notifier.openFile(trailingSpacePath);

      final state = container.read(provider);
      expect(state.tabs, hasLength(2));
      expect(state.tabs.map((t) => t.path).toList(), [
        plainPath,
        trailingSpacePath,
      ]);
      expect(notifier.controllerFor(plainPath)!.text, 'khong-cach');
      expect(notifier.controllerFor(trailingSpacePath)!.text, 'co-cach-cuoi');
    },
  );

  testWidgets(
    'S8: mobile truy cập lại được mọi tab đang mở kể cả tab bẩn/đã xóa; desktop khi đang lưu vô hiệu nút đóng với tooltip rõ ràng',
    (tester) async {
      // Phần 1: Desktop — nút đóng bị vô hiệu kèm tooltip 'Không thể đóng khi đang lưu'
      final desktopRepo = _buildDefaultRepo();
      final desktopContainer = regressionContainer(tester, desktopRepo);
      final desktopNotifier = desktopContainer.read(provider.notifier);
      await tester.pumpWidget(_wrapWorkbench(container: desktopContainer));
      await desktopNotifier.openFile(mainPath);
      await tester.pumpAndSettle();

      final pendingSave = Completer<ServerFileOpResult>();
      desktopRepo.onWrite = (_, _, _, _) => pendingSave.future;
      desktopNotifier.controllerFor(mainPath)!.text = 'dang-luu';
      await tester.pumpAndSettle();

      final saveFuture = desktopNotifier.saveTab(mainPath);
      await tester.pump();

      final closeFinder = find.byKey(
        const ValueKey('explore-tab-close:$mainPath'),
      );
      final closeInkWell = tester.widget<InkWell>(closeFinder);
      expect(closeInkWell.onTap, isNull);
      final closeTooltip = tester.widget<Tooltip>(
        find.ancestor(of: closeFinder, matching: find.byType(Tooltip)).first,
      );
      expect(closeTooltip.message, 'Không thể đóng khi đang lưu');

      pendingSave.complete(
        const ServerFileOpResult(ok: true, path: mainPath, mtimeMs: 1100),
      );
      await saveFuture;
      await tester.pumpAndSettle();

      // Phần 2: Mobile — mở tab bẩn rồi xóa thông thường, vẫn quay lại được qua danh sách tab mở
      tester.view.physicalSize = const Size(420, 760);
      tester.view.devicePixelRatio = 1.0;

      final mobileRepo = _buildDefaultRepo();
      final mobileExplore = _FakeExploreRepository();
      addTearDown(mobileExplore.dispose);
      final mobileContainer = _createContainer(
        filesRepo: mobileRepo,
        exploreRepo: mobileExplore,
      );
      addTearDown(mobileContainer.dispose);

      await tester.pumpWidget(
        _wrapWorkbench(container: mobileContainer, size: const Size(420, 760)),
      );
      await tester.pumpAndSettle();

      // Mở main.dart, sửa thành bản nháp rồi quay về cây thư mục
      await tester.tap(find.byKey(const ValueKey('tree-node:/ws/main.dart')));
      await tester.pumpAndSettle();
      final mobileNotifier = mobileContainer.read(provider.notifier);
      mobileNotifier.controllerFor(mainPath)!.text = 'ban-nhap-mobile';
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('explore-mobile-back')));
      await tester.pumpAndSettle();
      expect(find.byType(ProjectTreeExplorer), findsOneWidget);

      // Xóa tệp trên máy chủ (tab đã xóa thông thường, KHÔNG phải detached draft)
      mobileRepo.files.remove(mainPath);
      mobileRepo.tree['/ws']?.removeWhere((e) => e.path == mainPath);
      mobileNotifier.onPathDeleted(mainPath);
      await tester.pumpAndSettle();

      // Vẫn không hiện thanh tab desktop, nhưng có nút danh sách tab đang mở kèm chấm bẩn/đã xóa
      expect(find.byType(ExploreTabBar), findsNothing);
      expect(
        find.byKey(const Key('explore-mobile-tabs-button')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('explore-mobile-tabs-dirty-badge')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('explore-mobile-tabs-deleted-badge')),
        findsOneWidget,
      );

      // Người dùng chủ động bấm mở bottom sheet danh sách tab đang mở
      await tester.tap(find.byKey(const Key('explore-mobile-tabs-button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('explore-mobile-tabs-sheet')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-mobile-tab-item:$mainPath')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-mobile-tab-dirty:$mainPath')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('explore-mobile-tab-deleted:$mainPath')),
        findsOneWidget,
      );

      // Chọn lại tab đã xóa -> mở màn soạn thảo với nguyên bản nháp và nút Lưu lại thành tệp mới
      await tester.tap(
        find.byKey(const ValueKey('explore-mobile-tab-item:$mainPath')),
      );
      await tester.pumpAndSettle();

      expect(find.byType(CodeEditorPane), findsOneWidget);
      expect(mobileNotifier.controllerFor(mainPath)!.text, 'ban-nhap-mobile');
      expect(find.text('Tệp đã bị xóa'), findsOneWidget);
      expect(
        find.byKey(const Key('explore-deleted-save-as-new')),
        findsOneWidget,
      );
      // Từ màn soạn thảo mobile cũng có nút mở lại danh sách tab đang mở
      expect(
        find.byKey(const Key('explore-mobile-tabs-button')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'Callback onPathDeleted/onPathRenamed đến SỚM khi lượt lưu/đọc đang bay vẫn giữ nguyên bản nháp',
    (tester) async {
      final filesRepo = _buildDefaultRepo();
      final container = regressionContainer(tester, filesRepo);
      final notifier = container.read(provider.notifier);
      await tester.pumpWidget(_wrapWorkbench(container: container));
      await notifier.openFile(mainPath);
      await notifier.openFile(notesPath);
      await tester.pumpAndSettle();

      // 1. onPathDeleted đến SỚM ngay giữa lúc POST lưu main.dart đang bay (trước khi đối soát thư mục)
      final mainEditor = notifier.controllerFor(mainPath)!;
      mainEditor.text = 'nhap-main-dang-luu';
      final pendingWrite = Completer<ServerFileOpResult>();
      filesRepo.onWrite = (_, _, _, _) => pendingWrite.future;

      final saveMain = notifier.saveTab(mainPath, closeAfterSave: true);
      await tester.pump();
      expect(container.read(provider).tabByPath(mainPath)!.isSaving, isTrue);

      // Callback xóa đến sớm ngay sau DELETE ok
      notifier.onPathDeleted(mainPath);
      await tester.pump();
      expect(container.read(provider).tabByPath(mainPath)!.isSaving, isFalse);
      expect(
        container.read(provider).tabByPath(mainPath)!.isDeletedOnServer,
        isTrue,
      );

      // POST lưu cũ hoàn tất muộn -> bị bỏ qua qua operationGeneration, không đóng tab & không mất dirty
      pendingWrite.complete(
        const ServerFileOpResult(ok: true, path: mainPath, mtimeMs: 1500),
      );
      expect(await saveMain, isFalse);
      await tester.pumpAndSettle();
      expect(container.read(provider).tabByPath(mainPath), isNotNull);
      expect(mainEditor.text, 'nhap-main-dang-luu');
      expect(mainEditor.isDirty, isTrue);

      // 2. onPathRenamed đến SỚM ngay giữa lúc GET reload notes.txt đang bay
      final notesEditor = notifier.controllerFor(notesPath)!;
      notesEditor.text = 'nhap-notes-dang-doc';
      final pendingReload = Completer<ServerFileReadResponse>();
      filesRepo.onRead = (_) => pendingReload.future;

      final reloadNotes = notifier.reloadTab(notesPath);
      await tester.pump();
      expect(
        container.read(provider).tabByPath(notesPath)!.isReloading,
        isTrue,
      );

      const renamedNotes = '/ws/notes_renamed.txt';
      notifier.onPathRenamed(notesPath, renamedNotes);
      await tester.pump();
      expect(container.read(provider).tabByPath(notesPath), isNull);
      expect(
        container.read(provider).tabByPath(renamedNotes)!.isReloading,
        isFalse,
      );

      // GET reload cũ hoàn tất muộn -> bị bỏ qua, bản nháp ở tab mới đổi tên vẫn còn nguyên
      pendingReload.complete(
        const ServerFileReadResponse(
          ok: true,
          path: notesPath,
          name: 'notes.txt',
          size: 10,
          isBinary: false,
          content: 'noi-dung-cu',
          gitDiff: '',
          mtimeMs: 2200,
        ),
      );
      await reloadNotes;
      await tester.pumpAndSettle();

      expect(notifier.controllerFor(renamedNotes), same(notesEditor));
      expect(notesEditor.text, 'nhap-notes-dang-doc');
      expect(notesEditor.isDirty, isTrue);
    },
  );
}
