import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';

class _FakeExploreRepository implements ExploreRepository {
  final _controller = StreamController<String>.broadcast();
  final List<String> watched = [];
  final List<String> unwatched = [];

  @override
  Stream<String> get changedRooms => _controller.stream;

  @override
  String? roomOf(String path) => 'explore:$path';

  @override
  void unwatch(String path) => unwatched.add(path);

  @override
  void watch(String path) => watched.add(path);

  void emitChanged(String path) {
    if (!_controller.isClosed) {
      _controller.add('explore:$path');
    }
  }

  void dispose() => _controller.close();
}

class _FakeServerFilesRepository implements ServerFilesRepository {
  _FakeServerFilesRepository({
    required Map<String, List<ServerFileEntry>> initialTree,
  }) : tree = {
         for (final entry in initialTree.entries)
           entry.key: List<ServerFileEntry>.from(entry.value),
       };

  final Map<String, List<ServerFileEntry>> tree;
  final List<String> listCalls = [];
  final List<({String path, bool isDirectory})> createCalls = [];
  final List<({String from, String to})> renameCalls = [];
  final List<({String path, bool permanent})> deleteCalls = [];

  Future<ServerDirListResponse> Function(String path, bool showHidden)? onList;
  Future<ServerFileOpResult> Function(String path, bool isDirectory)? onCreate;
  Future<ServerFileOpResult> Function(String from, String to)? onRename;
  Future<ServerFileOpResult> Function(String path, bool permanent)? onDelete;

  static ServerFileEntry file(String path) {
    final name = path.split('/').last;
    return ServerFileEntry(
      name: name,
      path: path,
      isDir: false,
      size: 120,
      modifiedAt: DateTime(2026, 1, 1),
    );
  }

  static ServerFileEntry dir(String path) {
    final name = path.split('/').last;
    return ServerFileEntry(
      name: name,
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
    listCalls.add(path);
    if (onList != null) {
      return onList!(path, showHidden);
    }
    final entries = List<ServerFileEntry>.from(tree[path] ?? const []);
    return ServerDirListResponse(
      ok: true,
      currentPath: path,
      parentPath: _parentOf(path),
      entries: entries,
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
  Future<ServerFileOpResult> createServerPath({
    required String address,
    required String path,
    required bool isDirectory,
  }) async {
    createCalls.add((path: path, isDirectory: isDirectory));
    if (onCreate != null) {
      return onCreate!(path, isDirectory);
    }
    final parent = _parentOf(path);
    final list = tree.putIfAbsent(parent, () => []);
    list.add(isDirectory ? dir(path) : file(path));
    if (isDirectory) tree.putIfAbsent(path, () => []);
    return ServerFileOpResult(ok: true, path: path);
  }

  @override
  Future<ServerFileOpResult> renameServerPath({
    required String address,
    required String from,
    required String to,
  }) async {
    renameCalls.add((from: from, to: to));
    if (onRename != null) {
      return onRename!(from, to);
    }
    final parent = _parentOf(from);
    final list = tree[parent];
    if (list != null) {
      final idx = list.indexWhere((e) => e.path == from);
      if (idx >= 0) {
        final old = list[idx];
        list[idx] = old.isDir ? dir(to) : file(to);
      }
    }
    return ServerFileOpResult(ok: true, path: to);
  }

  @override
  Future<ServerFileOpResult> deleteServerPath({
    required String address,
    required String path,
    bool permanent = false,
  }) async {
    deleteCalls.add((path: path, permanent: permanent));
    if (onDelete != null) {
      return onDelete!(path, permanent);
    }
    final parent = _parentOf(path);
    tree[parent]?.removeWhere((e) => e.path == path);
    return ServerFileOpResult(ok: true, path: path, trashed: !permanent);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Không dùng ${invocation.memberName}');
}

Widget _wrapExplorer({
  required _FakeServerFilesRepository filesRepo,
  required _FakeExploreRepository exploreRepo,
  String rootPath = '/ws',
  String? selectedFilePath,
  ValueChanged<String>? onOpenFile,
  ValueChanged<String>? onPathCreated,
  void Function(String from, String to)? onPathRenamed,
  ValueChanged<String>? onPathDeleted,
  Map<String, ExplorerChangeStatus> fileStatuses = const {},
  bool disableAnimations = false,
}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: kDefaultThemeSeed,
      brightness: Brightness.dark,
    ),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(800, 600),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(
        body: SizedBox(
          width: 320,
          height: 560,
          child: ProjectTreeExplorer(
            serverAddress: 'http://127.0.0.1:8787',
            rootPath: rootPath,
            selectedFilePath: selectedFilePath,
            fileStatuses: fileStatuses,
            filesRepository: filesRepo,
            exploreRepository: exploreRepo,
            onOpenFile: onOpenFile ?? (_) {},
            onPathCreated: onPathCreated,
            onPathRenamed: onPathRenamed,
            onPathDeleted: onPathDeleted,
          ),
        ),
      ),
    ),
  );
}

_FakeServerFilesRepository _defaultRepo() => _FakeServerFilesRepository(
  initialTree: {
    '/ws': [
      _FakeServerFilesRepository.dir('/ws/lib'),
      _FakeServerFilesRepository.file('/ws/main.dart'),
      _FakeServerFilesRepository.file('/ws/README.md'),
    ],
    '/ws/lib': [_FakeServerFilesRepository.file('/ws/lib/app.dart')],
  },
);

void main() {
  testWidgets(
    'Tạo tệp mới: bận -> xong, đối soát GET, gọi onPathCreated và onOpenFile',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final createCompleter = Completer<ServerFileOpResult>();
      filesRepo.onCreate = (path, isDir) => createCompleter.future;

      final created = <String>[];
      final opened = <String>[];

      await tester.pumpWidget(
        _wrapExplorer(
          filesRepo: filesRepo,
          exploreRepo: exploreRepo,
          onPathCreated: created.add,
          onOpenFile: opened.add,
        ),
      );
      await tester.pumpAndSettle();

      final listCallsBefore = filesRepo.listCalls.length;

      await tester.tap(find.byTooltip('Tệp mới'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'notes.txt');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();

      // Đang bận: hiện 'Đang tạo…' và ThrottledSpinner, cây chưa tự chèn nút tệp giả
      expect(find.text('Đang tạo…'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);
      expect(
        find.byKey(const ValueKey('tree-node:/ws/notes.txt')),
        findsNothing,
      );

      // Server xác nhận ok -> cập nhật cây qua GET /api/files/list
      filesRepo.tree['/ws']!.add(
        _FakeServerFilesRepository.file('/ws/notes.txt'),
      );
      createCompleter.complete(
        const ServerFileOpResult(ok: true, path: '/ws/notes.txt'),
      );
      await tester.pumpAndSettle();

      expect(find.text('Đang tạo…'), findsNothing);
      expect(
        find.byKey(const ValueKey('tree-node:/ws/notes.txt')),
        findsOneWidget,
      );
      expect(find.text('notes.txt'), findsOneWidget);
      expect(filesRepo.listCalls.length, greaterThan(listCallsBefore));
      expect(filesRepo.listCalls.last, '/ws');
      expect(created, ['/ws/notes.txt']);
      expect(opened, ['/ws/notes.txt']);
    },
  );

  testWidgets('Tạo thư mục mới gọi onPathCreated nhưng không gọi onOpenFile', (
    tester,
  ) async {
    final filesRepo = _defaultRepo();
    final exploreRepo = _FakeExploreRepository();
    addTearDown(exploreRepo.dispose);

    final created = <String>[];
    final opened = <String>[];

    await tester.pumpWidget(
      _wrapExplorer(
        filesRepo: filesRepo,
        exploreRepo: exploreRepo,
        onPathCreated: created.add,
        onOpenFile: opened.add,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Thư mục mới'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'src');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(filesRepo.createCalls, [(path: '/ws/src', isDirectory: true)]);
    expect(find.text('src'), findsOneWidget);
    expect(created, ['/ws/src']);
    expect(opened, isEmpty);
  });

  testWidgets(
    'Tạo trùng tên / rỗng / chứa "/" báo lỗi tại chỗ và server exists trả "Tên đã tồn tại"',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      filesRepo.onCreate = (path, isDir) async => const ServerFileOpResult(
        ok: false,
        errorCode: 'exists',
        error: 'already exists',
      );

      await tester.pumpWidget(
        _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Tệp mới'));
      await tester.pumpAndSettle();

      // Rỗng
      await tester.enterText(find.byType(TextField), '   ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('Tên không được để trống'), findsOneWidget);
      expect(filesRepo.createCalls, isEmpty);

      // Chứa '/'
      await tester.enterText(find.byType(TextField), 'a/b.dart');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('Tên không được chứa /'), findsOneWidget);
      expect(filesRepo.createCalls, isEmpty);

      // Trùng tên anh em
      await tester.enterText(find.byType(TextField), 'main.dart');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(find.text('Tên đã tồn tại'), findsOneWidget);
      expect(filesRepo.createCalls, isEmpty);

      // Tên mới chưa có ở client, nhưng server báo exists -> tắt bận, hiện 'Tên đã tồn tại' & đối soát GET
      final listCallsBefore = filesRepo.listCalls.length;
      await tester.enterText(find.byType(TextField), 'race.dart');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(filesRepo.createCalls, hasLength(1));
      expect(find.text('Đang tạo…'), findsNothing);
      expect(find.text('Tên đã tồn tại'), findsOneWidget);
      expect(filesRepo.listCalls.length, greaterThan(listCallsBefore));
    },
  );

  testWidgets(
    'Đổi tên qua F2 chọn sẵn phần tên không gồm đuôi, bận -> xong, gọi onPathRenamed',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final renameCompleter = Completer<ServerFileOpResult>();
      filesRepo.onRename = (from, to) => renameCompleter.future;

      final renamed = <(String, String)>[];

      await tester.pumpWidget(
        _wrapExplorer(
          filesRepo: filesRepo,
          exploreRepo: exploreRepo,
          onPathRenamed: (from, to) => renamed.add((from, to)),
        ),
      );
      await tester.pumpAndSettle();

      // Tap vào main.dart để focus dòng, rồi nhấn F2
      await tester.tap(find.text('main.dart'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, 'main.dart');
      expect(field.controller!.selection.baseOffset, 0);
      expect(field.controller!.selection.extentOffset, 4); // "main"

      await tester.enterText(find.byType(TextField), 'index.dart');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();

      expect(find.textContaining('Đang đổi tên…'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);

      // Server trả ok
      filesRepo.tree['/ws']!.removeWhere((e) => e.path == '/ws/main.dart');
      filesRepo.tree['/ws']!.add(
        _FakeServerFilesRepository.file('/ws/index.dart'),
      );
      renameCompleter.complete(
        const ServerFileOpResult(ok: true, path: '/ws/index.dart'),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('Đang đổi tên…'), findsNothing);
      expect(find.text('index.dart'), findsOneWidget);
      expect(find.text('main.dart'), findsNothing);
      expect(renamed, [('/ws/main.dart', '/ws/index.dart')]);
    },
  );

  testWidgets(
    'Xóa thư mục có xác nhận (gồm toàn bộ nội dung), hủy không gọi server, xác nhận gọi onPathDeleted',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final deleted = <String>[];

      await tester.pumpWidget(
        _wrapExplorer(
          filesRepo: filesRepo,
          exploreRepo: exploreRepo,
          onPathDeleted: deleted.add,
        ),
      );
      await tester.pumpAndSettle();

      // Tap vào thư mục lib để active, nhấn Delete
      await tester.tap(find.text('lib'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();

      expect(find.textContaining('gồm toàn bộ nội dung'), findsOneWidget);
      expect(find.text('Chuyển vào thùng rác'), findsOneWidget);
      expect(find.text('Hủy'), findsOneWidget);

      // Hủy -> không gọi delete
      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
      expect(filesRepo.deleteCalls, isEmpty);

      // Mở lại hộp xác nhận và đồng ý
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chuyển vào thùng rác'));
      await tester.pumpAndSettle();

      expect(filesRepo.deleteCalls, [(path: '/ws/lib', permanent: false)]);
      expect(find.text('lib'), findsNothing);
      expect(deleted, ['/ws/lib']);
    },
  );

  testWidgets(
    'trash_unavailable dẫn tới xác nhận "Xóa vĩnh viễn" rồi gửi permanent=true',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final deleted = <String>[];
      filesRepo.onDelete = (path, permanent) async {
        if (!permanent) {
          return const ServerFileOpResult(
            ok: false,
            errorCode: 'trash_unavailable',
            error: 'trash not available',
          );
        }
        filesRepo.tree['/ws']!.removeWhere((e) => e.path == path);
        return ServerFileOpResult(ok: true, path: path, trashed: false);
      };

      await tester.pumpWidget(
        _wrapExplorer(
          filesRepo: filesRepo,
          exploreRepo: exploreRepo,
          onPathDeleted: deleted.add,
        ),
      );
      await tester.pumpAndSettle();

      // Mở menu chuột phải trên README.md -> Xóa
      final center = tester.getCenter(find.text('README.md'));
      await tester.tapAt(center, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();

      expect(find.text('Tệp mới'), findsOneWidget);
      expect(find.text('Thư mục mới'), findsOneWidget);
      expect(find.text('Đổi tên'), findsOneWidget);
      expect(find.text('Xóa'), findsOneWidget);
      expect(find.text('Sao chép đường dẫn'), findsOneWidget);
      expect(find.text('Sao chép đường dẫn tương đối'), findsOneWidget);
      expect(find.text('Làm mới'), findsOneWidget);

      await tester.tap(find.text('Xóa'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Chuyển vào thùng rác'));
      await tester.pumpAndSettle();

      // Không kẹt bận, bật hộp hỏi tiếp 'Xóa vĩnh viễn'
      expect(find.textContaining('Đang xóa…'), findsNothing);
      expect(find.text('Xóa vĩnh viễn'), findsOneWidget);

      await tester.tap(find.text('Xóa vĩnh viễn'));
      await tester.pumpAndSettle();

      expect(filesRepo.deleteCalls, [
        (path: '/ws/README.md', permanent: false),
        (path: '/ws/README.md', permanent: true),
      ]);
      expect(find.text('README.md'), findsNothing);
      expect(deleted, ['/ws/README.md']);
    },
  );

  testWidgets('Lỗi network không kẹt trạng thái bận và cho phép thử lại', (
    tester,
  ) async {
    final filesRepo = _defaultRepo();
    final exploreRepo = _FakeExploreRepository();
    addTearDown(exploreRepo.dispose);

    var attempt = 0;
    filesRepo.onRename = (from, to) async {
      attempt++;
      if (attempt == 1) {
        return const ServerFileOpResult(
          ok: false,
          errorCode: 'network',
          error: 'SocketException',
        );
      }
      filesRepo.tree['/ws']!.removeWhere((e) => e.path == from);
      filesRepo.tree['/ws']!.add(_FakeServerFilesRepository.file(to));
      return ServerFileOpResult(ok: true, path: to);
    };

    await tester.pumpWidget(
      _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
    );
    await tester.pumpAndSettle();

    // Đổi tên main.dart -> fail network
    await tester.tap(find.text('main.dart'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'renamed.dart');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(find.textContaining('Đang đổi tên…'), findsNothing);
    expect(find.text('Không kết nối được máy chủ'), findsOneWidget);
    expect(find.text('main.dart'), findsOneWidget);

    // Dòng không bị khóa -> đổi tên lại thành công
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'renamed.dart');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(find.text('Không kết nối được máy chủ'), findsNothing);
    expect(find.text('renamed.dart'), findsOneWidget);
  });

  testWidgets(
    'Tệp đang chọn -> Tệp mới từ menu ngữ cảnh tạo trong thư mục cha và Thu gọn tất cả hoạt động',
    (tester) async {
      final filesRepo = _defaultRepo();
      final exploreRepo = _FakeExploreRepository();
      addTearDown(exploreRepo.dispose);

      final created = <String>[];
      await tester.pumpWidget(
        _wrapExplorer(
          filesRepo: filesRepo,
          exploreRepo: exploreRepo,
          onPathCreated: created.add,
          disableAnimations: true,
        ),
      );
      await tester.pumpAndSettle();

      // Mở thư mục lib
      await tester.tap(find.text('lib'));
      await tester.pumpAndSettle();
      expect(find.text('app.dart'), findsOneWidget);

      // Chuột phải trên app.dart -> Tệp mới (phải tạo trong /ws/lib)
      await tester.tapAt(
        tester.getCenter(find.text('app.dart')),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tệp mới'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'utils.dart');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(filesRepo.createCalls, [
        (path: '/ws/lib/utils.dart', isDirectory: false),
      ]);
      expect(created, ['/ws/lib/utils.dart']);

      // Thu gọn tất cả
      await tester.tap(find.byTooltip('Thu gọn tất cả'));
      await tester.pumpAndSettle();
      expect(find.text('app.dart'), findsNothing);
      expect(find.text('utils.dart'), findsNothing);
    },
  );

  group('T17 — B6 và S4-S6', () {
    testWidgets(
      'B6: onPathRenamed gọi ngay sau server ok trước khi GET thư mục xong',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        final renamed = <(String, String)>[];
        Completer<ServerDirListResponse>? reconcileCompleter;
        var blockNextRootList = false;

        filesRepo.onList = (path, showHidden) async {
          if (path == '/ws' && blockNextRootList) {
            blockNextRootList = false;
            reconcileCompleter = Completer<ServerDirListResponse>();
            return reconcileCompleter!.future;
          }
          return ServerDirListResponse(
            ok: true,
            currentPath: path,
            parentPath: '/',
            entries: List<ServerFileEntry>.from(
              filesRepo.tree[path] ?? const [],
            ),
          );
        };

        filesRepo.onRename = (from, to) async {
          filesRepo.tree['/ws']!.removeWhere((e) => e.path == from);
          filesRepo.tree['/ws']!.add(_FakeServerFilesRepository.file(to));
          blockNextRootList = true;
          return ServerFileOpResult(ok: true, path: to);
        };

        await tester.pumpWidget(
          _wrapExplorer(
            filesRepo: filesRepo,
            exploreRepo: exploreRepo,
            onPathRenamed: (from, to) => renamed.add((from, to)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('main.dart'));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.f2);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'renamed.dart');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();

        // Callback đã được gọi ngay dù GET đối soát thư mục chưa hoàn thành
        expect(reconcileCompleter, isNotNull);
        expect(reconcileCompleter!.isCompleted, isFalse);
        expect(renamed, [('/ws/main.dart', '/ws/renamed.dart')]);

        reconcileCompleter!.complete(
          ServerDirListResponse(
            ok: true,
            currentPath: '/ws',
            parentPath: '/',
            entries: List<ServerFileEntry>.from(filesRepo.tree['/ws']!),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('renamed.dart'), findsOneWidget);
      },
    );

    testWidgets(
      'B6: onPathRenamed vẫn được gọi khi cây bị unmount trước lúc server trả ok',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        final renameCompleter = Completer<ServerFileOpResult>();
        filesRepo.onRename = (from, to) => renameCompleter.future;

        final renamed = <(String, String)>[];

        await tester.pumpWidget(
          _wrapExplorer(
            filesRepo: filesRepo,
            exploreRepo: exploreRepo,
            onPathRenamed: (from, to) => renamed.add((from, to)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('main.dart'));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.f2);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'moved.dart');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();

        // Unmount cây khi lệnh đổi tên còn đang bay
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        renameCompleter.complete(
          const ServerFileOpResult(ok: true, path: '/ws/moved.dart'),
        );
        await tester.pump();

        expect(renamed, [('/ws/main.dart', '/ws/moved.dart')]);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'B6: onPathDeleted gọi ngay sau server ok trước khi GET thư mục xong và khi unmount giữa chừng',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        final deleted = <String>[];
        Completer<ServerDirListResponse>? reconcileCompleter;
        var blockNextRootList = false;

        filesRepo.onList = (path, showHidden) async {
          if (path == '/ws' && blockNextRootList) {
            blockNextRootList = false;
            reconcileCompleter = Completer<ServerDirListResponse>();
            return reconcileCompleter!.future;
          }
          return ServerDirListResponse(
            ok: true,
            currentPath: path,
            parentPath: '/',
            entries: List<ServerFileEntry>.from(
              filesRepo.tree[path] ?? const [],
            ),
          );
        };

        filesRepo.onDelete = (path, permanent) async {
          filesRepo.tree['/ws']!.removeWhere((e) => e.path == path);
          blockNextRootList = true;
          return ServerFileOpResult(ok: true, path: path, trashed: true);
        };

        await tester.pumpWidget(
          _wrapExplorer(
            filesRepo: filesRepo,
            exploreRepo: exploreRepo,
            onPathDeleted: deleted.add,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('README.md'));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chuyển vào thùng rác'));
        await tester.pump();

        // Callback được gọi trước khi GET thư mục hoàn thành
        expect(reconcileCompleter, isNotNull);
        expect(reconcileCompleter!.isCompleted, isFalse);
        expect(deleted, ['/ws/README.md']);

        // Unmount trong khi GET đối soát vẫn đang chờ
        await tester.pumpWidget(const SizedBox.shrink());
        reconcileCompleter!.complete(
          ServerDirListResponse(
            ok: true,
            currentPath: '/ws',
            parentPath: '/',
            entries: List<ServerFileEntry>.from(filesRepo.tree['/ws']!),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'B6: onPathDeleted vẫn được gọi khi cây bị unmount trước lúc delete trả ok',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        final deleteCompleter = Completer<ServerFileOpResult>();
        filesRepo.onDelete = (path, permanent) => deleteCompleter.future;
        final deleted = <String>[];

        await tester.pumpWidget(
          _wrapExplorer(
            filesRepo: filesRepo,
            exploreRepo: exploreRepo,
            onPathDeleted: deleted.add,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('README.md'));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chuyển vào thùng rác'));
        await tester.pump();

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        deleteCompleter.complete(
          const ServerFileOpResult(
            ok: true,
            path: '/ws/README.md',
            trashed: true,
          ),
        );
        await tester.pump();

        expect(deleted, ['/ws/README.md']);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'S4: tên bắt đầu/kết thúc bằng khoảng trắng báo lỗi tại chỗ, không trim âm thầm và so trùng nguyên văn',
      (tester) async {
        final filesRepo = _FakeServerFilesRepository(
          initialTree: {
            '/ws': [
              _FakeServerFilesRepository.file('/ws/main.dart'),
              _FakeServerFilesRepository.file('/ws/spaced.dart '),
            ],
          },
        );
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        await tester.pumpWidget(
          _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
        );
        await tester.pumpAndSettle();

        // Tạo mới có khoảng trắng cuối / đầu -> báo lỗi tại chỗ
        await tester.tap(find.byTooltip('Tệp mới'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'notes.txt ');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(
          find.text('Tên không được bắt đầu hoặc kết thúc bằng khoảng trắng'),
          findsOneWidget,
        );
        expect(filesRepo.createCalls, isEmpty);

        await tester.enterText(find.byType(TextField), ' notes.txt');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(
          find.text('Tên không được bắt đầu hoặc kết thúc bằng khoảng trắng'),
          findsOneWidget,
        );
        expect(filesRepo.createCalls, isEmpty);

        // Toàn khoảng trắng -> vẫn lỗi rỗng
        await tester.enterText(find.byType(TextField), '   ');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(find.text('Tên không được để trống'), findsOneWidget);
        expect(filesRepo.createCalls, isEmpty);

        // So sánh trùng tên anh em nguyên văn: anh em là 'spaced.dart ', tạo 'spaced.dart' không bị trùng
        await tester.enterText(find.byType(TextField), 'spaced.dart');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(filesRepo.createCalls, [
          (path: '/ws/spaced.dart', isDirectory: false),
        ]);

        // Đổi tên 'main.dart' thành 'main.dart ' -> không được âm thầm hủy, phải báo lỗi khoảng trắng
        await tester.tap(find.text('main.dart'));
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.f2);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'main.dart ');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(
          find.text('Tên không được bắt đầu hoặc kết thúc bằng khoảng trắng'),
          findsOneWidget,
        );
        expect(filesRepo.renameCalls, isEmpty);
      },
    );

    testWidgets(
      'S5: không gọi requestFocus sau dispose khi hộp xóa vĩnh viễn đang mở',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        filesRepo.onDelete = (path, permanent) async =>
            const ServerFileOpResult(
              ok: false,
              errorCode: 'trash_unavailable',
              error: 'no trash',
            );

        await tester.pumpWidget(
          _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('README.md'));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chuyển vào thùng rác'));
        await tester.pumpAndSettle();

        expect(find.text('Xóa vĩnh viễn'), findsOneWidget);

        // Unmount toàn bộ widget khi dialog xác nhận xóa vĩnh viễn còn mở
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'S6: phản hồi danh sách đảo thứ tự không ghi đè phản hồi mới hơn',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        final firstRefresh = Completer<ServerDirListResponse>();
        final secondRefresh = Completer<ServerDirListResponse>();
        var libRefreshCount = 0;
        var interceptLib = false;

        filesRepo.onList = (path, showHidden) async {
          if (path == '/ws/lib' && interceptLib) {
            libRefreshCount++;
            if (libRefreshCount == 1) return firstRefresh.future;
            if (libRefreshCount == 2) return secondRefresh.future;
          }
          return ServerDirListResponse(
            ok: true,
            currentPath: path,
            parentPath: path == '/ws' ? '/' : '/ws',
            entries: List<ServerFileEntry>.from(
              filesRepo.tree[path] ?? const [],
            ),
          );
        };

        await tester.pumpWidget(
          _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
        );
        await tester.pumpAndSettle();

        // Mở thư mục lib
        await tester.tap(find.text('lib'));
        await tester.pumpAndSettle();
        expect(find.text('app.dart'), findsOneWidget);

        // Phát 2 lần thay đổi liên tiếp cho /ws/lib
        interceptLib = true;
        exploreRepo.emitChanged('/ws/lib');
        await tester.pump();
        exploreRepo.emitChanged('/ws/lib');
        await tester.pump();
        expect(libRefreshCount, 2);

        // Phản hồi mới (thứ 2) về trước
        secondRefresh.complete(
          ServerDirListResponse(
            ok: true,
            currentPath: '/ws/lib',
            parentPath: '/ws',
            entries: [_FakeServerFilesRepository.file('/ws/lib/newest.dart')],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('newest.dart'), findsOneWidget);

        // Phản hồi cũ (thứ 1) về sau -> phải bị bỏ qua (kể cả khi thành công hoặc lỗi)
        firstRefresh.complete(
          ServerDirListResponse(
            ok: true,
            currentPath: '/ws/lib',
            parentPath: '/ws',
            entries: [_FakeServerFilesRepository.file('/ws/lib/stale.dart')],
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('newest.dart'), findsOneWidget);
        expect(find.text('stale.dart'), findsNothing);
      },
    );

    testWidgets(
      'S6: lỗi đối soát thư mục con hiện nhãn lỗi tiếng Việt + Thử lại và hồi phục được',
      (tester) async {
        final filesRepo = _defaultRepo();
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        var failLib = false;
        filesRepo.onList = (path, showHidden) async {
          if (path == '/ws/lib' && failLib) {
            return const ServerDirListResponse(
              ok: false,
              currentPath: '/ws/lib',
              parentPath: '/ws',
              entries: [],
              error: 'Mất kết nối',
            );
          }
          return ServerDirListResponse(
            ok: true,
            currentPath: path,
            parentPath: path == '/ws' ? '/' : '/ws',
            entries: List<ServerFileEntry>.from(
              filesRepo.tree[path] ?? const [],
            ),
          );
        };

        await tester.pumpWidget(
          _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('lib'));
        await tester.pumpAndSettle();
        expect(find.text('app.dart'), findsOneWidget);

        // Đối soát thư mục con bị lỗi
        failLib = true;
        exploreRepo.emitChanged('/ws/lib');
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tree-folder-error:/ws/lib')),
          findsOneWidget,
        );
        expect(find.textContaining('Không tải được thư mục'), findsOneWidget);
        expect(find.text('Thử lại'), findsOneWidget);

        // Hết lỗi, bấm Thử lại -> nạp lại và ẩn lỗi
        failLib = false;
        await tester.tap(find.text('Thử lại'));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tree-folder-error:/ws/lib')),
          findsNothing,
        );
        expect(find.text('app.dart'), findsOneWidget);
      },
    );

    testWidgets(
      'Nhãn trạng thái: Đang tải thư mục…, Thư mục trống (gốc và thư mục con) và Thử lại khi lỗi gốc',
      (tester) async {
        final rootCompleter = Completer<ServerDirListResponse>();
        final filesRepo = _FakeServerFilesRepository(
          initialTree: {
            '/ws': [_FakeServerFilesRepository.dir('/ws/empty')],
            '/ws/empty': [],
          },
        );
        final exploreRepo = _FakeExploreRepository();
        addTearDown(exploreRepo.dispose);

        var initialCall = true;
        var failRootReconcile = false;
        filesRepo.onList = (path, showHidden) async {
          if (path == '/ws' && initialCall) {
            initialCall = false;
            return rootCompleter.future;
          }
          if (path == '/ws' && failRootReconcile) {
            return const ServerDirListResponse(
              ok: false,
              currentPath: '/ws',
              parentPath: '/',
              entries: [],
              error: 'Lỗi máy chủ',
            );
          }
          return ServerDirListResponse(
            ok: true,
            currentPath: path,
            parentPath: path == '/ws' ? '/' : '/ws',
            entries: List<ServerFileEntry>.from(
              filesRepo.tree[path] ?? const [],
            ),
          );
        };

        await tester.pumpWidget(
          _wrapExplorer(filesRepo: filesRepo, exploreRepo: exploreRepo),
        );
        await tester.pump();

        // Đang tải gốc lần đầu
        expect(find.text('Đang tải thư mục…'), findsOneWidget);
        expect(find.byType(ThrottledSpinner), findsOneWidget);

        // Hoàn thành tải gốc
        rootCompleter.complete(
          ServerDirListResponse(
            ok: true,
            currentPath: '/ws',
            parentPath: '/',
            entries: [_FakeServerFilesRepository.dir('/ws/empty')],
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Đang tải thư mục…'), findsNothing);
        expect(find.text('empty'), findsOneWidget);

        // Mở thư mục con trống -> hiện 'Thư mục trống'
        await tester.tap(find.text('empty'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tree-empty:/ws/empty')),
          findsOneWidget,
        );
        expect(find.text('Thư mục trống'), findsOneWidget);

        // Lỗi đối soát thư mục gốc khi đã có dữ liệu -> giữ cây + hiện banner lỗi + Thử lại
        failRootReconcile = true;
        exploreRepo.emitChanged('/ws');
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tree-root-error-banner')),
          findsOneWidget,
        );
        expect(find.text('empty'), findsOneWidget);
        expect(find.text('Thử lại'), findsOneWidget);

        failRootReconcile = false;
        await tester.tap(find.text('Thử lại'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tree-root-error-banner')),
          findsNothing,
        );
      },
    );
  });
}
