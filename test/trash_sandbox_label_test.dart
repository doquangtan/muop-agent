import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';
import 'package:muop_agent/features/trash/domain/trash_repository.dart';
import 'package:muop_agent/features/trash/presentation/trash_screen.dart';

/// Repository giả chỉ trả một snapshot cố định (không thao tác khôi phục/xóa).
class _StaticTrashRepository implements TrashRepository {
  _StaticTrashRepository(this.snapshot);

  final TrashSnapshot snapshot;

  @override
  Future<TrashSnapshot?> fetchTrash(String address) async => snapshot;

  @override
  Future<ServerActionResult> restore({
    required String address,
    required String kind,
    required String id,
  }) async => const ServerActionResult(ok: true, message: 'ok');

  @override
  Future<ServerActionResult> purge({
    required String address,
    required String kind,
    required String id,
  }) async => const ServerActionResult(ok: true, message: 'ok');

  @override
  Future<ServerActionResult> purgeAll({required String address}) async =>
      const ServerActionResult(ok: true, message: 'ok');
}

const _sandboxConv = TrashConversation(
  id: 'cid-sb',
  title: 'Hội thoại sandbox',
  projectName: 'demo',
  projectPath: '/root/demo',
  source: 'claude-cli',
  hiddenAt: '2026-12-11T08:00:00Z',
  accountId: 'acc-dev',
  accountLabel: 'Dev',
);

const _mainConv = TrashConversation(
  id: 'cid-main',
  title: 'Hội thoại chính',
  projectName: 'demo',
  projectPath: '/root/demo',
  source: 'claude-cli',
  hiddenAt: '2026-12-11T08:00:00Z',
);

void main() {
  Future<void> pump(WidgetTester tester, TrashSnapshot snapshot) async {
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
          repository: _StaticTrashRepository(snapshot),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('conversation sandbox hiện chip nhãn tài khoản', (tester) async {
    await pump(
      tester,
      const TrashSnapshot(conversations: [_sandboxConv], projects: []),
    );
    expect(
      find.byKey(const Key('trash-row-conversation-cid-sb')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('trash-account-chip-conversation-cid-sb')),
      findsOneWidget,
    );
    expect(find.text('Dev'), findsOneWidget);
  });

  testWidgets('conversation Main không hiện chip tài khoản', (tester) async {
    await pump(
      tester,
      const TrashSnapshot(conversations: [_mainConv], projects: []),
    );
    expect(
      find.byKey(const Key('trash-row-conversation-cid-main')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('trash-account-chip-conversation-cid-main')),
      findsNothing,
    );
    expect(find.text('Hội thoại chính'), findsOneWidget);
  });

  testWidgets('sandbox thiếu nhãn dùng chữ dự phòng', (tester) async {
    const unlabeled = TrashConversation(
      id: 'cid-x',
      title: 'Không nhãn',
      projectName: 'demo',
      projectPath: '/root/demo',
      source: 'agy',
      hiddenAt: '2026-12-11T08:00:00Z',
      accountId: 'acc-9',
    );
    await pump(
      tester,
      const TrashSnapshot(conversations: [unlabeled], projects: []),
    );
    expect(find.text('Tài khoản phụ'), findsOneWidget);
  });
}
