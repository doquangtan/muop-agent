import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';
import 'package:muop_agent/features/trash/domain/trash_repository.dart';
import 'package:muop_agent/features/trash/presentation/trash_screen.dart';

/// Repository giả: danh sách thùng rác thay đổi theo thao tác, kết quả và độ trễ điều khiển được.
class FakeTrashRepository implements TrashRepository {
  FakeTrashRepository(this.snapshot);

  TrashSnapshot? snapshot;
  bool fetchFails = false;
  ServerActionResult restoreResult = const ServerActionResult(
    ok: true,
    message: 'ok',
  );
  ServerActionResult purgeResult = const ServerActionResult(
    ok: true,
    message: 'ok',
  );
  ServerActionResult purgeAllResult = const ServerActionResult(
    ok: true,
    message: 'Đã xóa vĩnh viễn 2 mục',
  );
  Completer<void>? gate;
  final calls = <String>[];

  @override
  Future<TrashSnapshot?> fetchTrash(String address) async {
    calls.add('fetch');
    if (fetchFails) return null;
    return snapshot;
  }

  @override
  Future<ServerActionResult> restore({
    required String address,
    required String kind,
    required String id,
  }) async {
    calls.add('restore:$kind:$id');
    if (gate != null) await gate!.future;
    if (restoreResult.ok) _drop(kind, id);
    return restoreResult;
  }

  @override
  Future<ServerActionResult> purge({
    required String address,
    required String kind,
    required String id,
  }) async {
    calls.add('purge:$kind:$id');
    if (gate != null) await gate!.future;
    if (purgeResult.ok) _drop(kind, id);
    return purgeResult;
  }

  @override
  Future<ServerActionResult> purgeAll({required String address}) async {
    calls.add('purgeAll');
    if (gate != null) await gate!.future;
    if (purgeAllResult.ok) {
      snapshot = const TrashSnapshot(conversations: [], projects: []);
    }
    return purgeAllResult;
  }

  void _drop(String kind, String id) {
    final s = snapshot;
    if (s == null) return;
    snapshot = TrashSnapshot(
      conversations: kind == 'conversation'
          ? s.conversations.where((c) => c.id != id).toList()
          : s.conversations,
      projects: kind == 'project'
          ? s.projects.where((p) => p.name != id).toList()
          : s.projects,
    );
  }
}

TrashSnapshot sample() => const TrashSnapshot(
  conversations: [
    TrashConversation(
      id: 'cid-1',
      title: 'Hội thoại thử',
      projectName: 'demo',
      projectPath: '/root/demo',
      source: 'agy',
      hiddenAt: '2026-12-11T08:00:00Z',
    ),
  ],
  projects: [
    TrashProject(
      name: 'old-proj',
      projectPath: '/root/old-proj',
      sessionCount: 3,
      hiddenAt: '2026-12-10T08:00:00Z',
    ),
  ],
);

void main() {
  Future<void> pump(WidgetTester tester, FakeTrashRepository repo) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: TrashScreenView(
          serverAddress: 'http://127.0.0.1:8787',
          repository: repo,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('tải xong hiện project và conversation với hai nút mỗi dòng', (
    tester,
  ) async {
    await pump(tester, FakeTrashRepository(sample()));
    expect(find.byKey(const Key('trash-list')), findsOneWidget);
    expect(find.text('old-proj'), findsOneWidget);
    expect(find.text('Hội thoại thử'), findsOneWidget);
    expect(
      find.byKey(const Key('trash-restore-project-old-proj')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('trash-purge-conversation-cid-1')),
      findsOneWidget,
    );
  });

  testWidgets('thùng rác trống có nhãn rõ ràng', (tester) async {
    await pump(
      tester,
      FakeTrashRepository(const TrashSnapshot(conversations: [], projects: [])),
    );
    expect(find.byKey(const Key('trash-empty')), findsOneWidget);
    expect(find.text('Thùng rác trống'), findsOneWidget);
  });

  testWidgets('không tải được thì báo lỗi và có nút thử lại', (tester) async {
    final repo = FakeTrashRepository(null)..fetchFails = true;
    await pump(tester, repo);
    expect(find.byKey(const Key('trash-error')), findsOneWidget);
    repo.fetchFails = false;
    repo.snapshot = sample();
    await tester.tap(find.text('Thử lại'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('trash-list')), findsOneWidget);
  });

  testWidgets('khôi phục: hiện đang khôi phục, rồi đối soát và dòng biến mất', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample())..gate = Completer<void>();
    await pump(tester, repo);

    await tester.tap(find.byKey(const Key('trash-restore-conversation-cid-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đang khôi phục…'), findsOneWidget);
    expect(
      find.byKey(const Key('trash-restore-conversation-cid-1')),
      findsNothing,
    );

    repo.gate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.calls, contains('restore:conversation:cid-1'));
    expect(
      repo.calls.where((c) => c == 'fetch').length,
      2,
      reason: 'đối soát bằng GET sau khi máy chủ xác nhận',
    );
    expect(find.byKey(const Key('trash-row-conversation-cid-1')), findsNothing);
    expect(find.byKey(const Key('trash-row-project-old-proj')), findsOneWidget);
  });

  testWidgets('khôi phục thất bại: giữ dòng, báo lỗi, mở lại nút', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample())
      ..restoreResult = const ServerActionResult(ok: false, error: 'Lỗi thử');
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('trash-restore-conversation-cid-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Lỗi thử'), findsOneWidget);
    expect(
      find.byKey(const Key('trash-row-conversation-cid-1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('trash-restore-conversation-cid-1')),
      findsOneWidget,
    );
  });

  testWidgets('xóa vĩnh viễn conversation: hủy thì không gọi máy chủ', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample());
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('trash-purge-conversation-cid-1')));
    await tester.pump();
    expect(find.text('Xóa vĩnh viễn conversation?'), findsOneWidget);
    await tester.tap(find.text('Hủy'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.calls.where((c) => c.startsWith('purge')), isEmpty);
  });

  testWidgets('xóa vĩnh viễn conversation: xác nhận gọi purge rồi đối soát', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample());
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('trash-purge-conversation-cid-1')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('trash-confirm-purge')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.calls, contains('purge:conversation:cid-1'));
    expect(find.byKey(const Key('trash-row-conversation-cid-1')), findsNothing);
  });

  testWidgets('xóa vĩnh viễn project: phải gõ đúng tên mới bấm được', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample());
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('trash-purge-project-old-proj')));
    await tester.pump();
    expect(find.text('Xóa vĩnh viễn project "old-proj"?'), findsOneWidget);

    FilledButton confirm() => tester.widget<FilledButton>(
      find.byKey(const Key('trash-confirm-purge')),
    );
    expect(confirm().onPressed, isNull);

    await tester.enterText(
      find.byKey(const Key('trash-confirm-name-field')),
      'old',
    );
    await tester.pump();
    expect(
      confirm().onPressed,
      isNull,
      reason: 'gõ thiếu tên thì chưa cho xóa',
    );

    await tester.enterText(
      find.byKey(const Key('trash-confirm-name-field')),
      'old-proj',
    );
    await tester.pump();
    expect(confirm().onPressed, isNotNull);

    await tester.tap(find.byKey(const Key('trash-confirm-purge')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.calls, contains('purge:project:old-proj'));
    expect(find.byKey(const Key('trash-row-project-old-proj')), findsNothing);
  });

  testWidgets('xóa vĩnh viễn thất bại: giữ dòng và báo lỗi từ máy chủ', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample())
      ..purgeResult = const ServerActionResult(
        ok: false,
        error: 'Project đang có lượt chạy',
      );
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('trash-purge-conversation-cid-1')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('trash-confirm-purge')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Project đang có lượt chạy'), findsOneWidget);
    expect(
      find.byKey(const Key('trash-row-conversation-cid-1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('trash-purge-conversation-cid-1')),
      findsOneWidget,
    );
  });

  testWidgets(
    'xóa tất cả chỉ hiện khi thùng rác có mục; hủy thì không gọi máy chủ',
    (tester) async {
      final repo = FakeTrashRepository(sample());
      await pump(tester, repo);
      expect(find.byKey(const ValueKey('purge-all-button')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('purge-all-button')));
      await tester.pump();
      expect(find.text('Xóa vĩnh viễn tất cả?'), findsOneWidget);
      await tester.tap(find.text('Hủy'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(repo.calls, isNot(contains('purgeAll')));
    },
  );

  testWidgets('thùng rác trống thì không có nút xóa tất cả', (tester) async {
    await pump(
      tester,
      FakeTrashRepository(const TrashSnapshot(conversations: [], projects: [])),
    );
    expect(find.byKey(const ValueKey('purge-all-button')), findsNothing);
    expect(find.byKey(const Key('trash-empty')), findsOneWidget);
  });

  testWidgets(
    'xóa tất cả: phải gõ CONFIRM; đang xóa thì khóa các nút, xong thì đối soát',
    (tester) async {
      final repo = FakeTrashRepository(sample())..gate = Completer<void>();
      await pump(tester, repo);
      await tester.tap(find.byKey(const ValueKey('purge-all-button')));
      await tester.pump();
      expect(find.text('Gõ CONFIRM để xác nhận'), findsOneWidget);

      FilledButton confirm() => tester.widget<FilledButton>(
        find.byKey(const Key('trash-confirm-purge-all')),
      );
      final confirmationField = find.byKey(
        const Key('trash-confirm-purge-all-field'),
      );
      expect(confirm().onPressed, isNull);
      await tester.enterText(confirmationField, 'XÓA');
      await tester.pump();
      expect(confirm().onPressed, isNull);
      await tester.enterText(confirmationField, 'confirm');
      await tester.pump();
      expect(
        confirm().onPressed,
        isNull,
        reason: 'gõ chữ thường thì chưa cho xóa',
      );
      await tester.enterText(confirmationField, 'CONFIRM');
      await tester.pump();
      expect(confirm().onPressed, isNotNull);

      await tester.tap(find.byKey(const Key('trash-confirm-purge-all')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // Đang chờ máy chủ: nhãn bận hiện ngay và nút từng dòng bị khóa
      expect(find.byKey(const Key('trash-purge-all-busy')), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('trash-restore-project-old-proj')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('trash-purge-conversation-cid-1')),
            )
            .onPressed,
        isNull,
      );

      repo.gate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(repo.calls, contains('purgeAll'));
      expect(find.byKey(const Key('trash-empty')), findsOneWidget);
      expect(find.text('Đã xóa vĩnh viễn 2 mục'), findsOneWidget);
    },
  );

  testWidgets('xóa tất cả thất bại: giữ danh sách, báo lỗi, mở lại nút', (
    tester,
  ) async {
    final repo = FakeTrashRepository(sample())
      ..purgeAllResult = const ServerActionResult(
        ok: false,
        error: 'Đã xóa 1 mục, còn 1 mục chưa xóa được',
      );
    await pump(tester, repo);
    await tester.tap(find.byKey(const ValueKey('purge-all-button')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const Key('trash-confirm-purge-all-field')),
      'CONFIRM',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('trash-confirm-purge-all')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đã xóa 1 mục, còn 1 mục chưa xóa được'), findsOneWidget);
    // Đối soát: danh sách vẫn còn đủ, nút xóa tất cả bấm lại được
    expect(find.byKey(const Key('trash-row-project-old-proj')), findsOneWidget);
    expect(find.byKey(const ValueKey('purge-all-button')), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const ValueKey('purge-all-button')),
          )
          .onPressed,
      isNotNull,
    );
  });
}
