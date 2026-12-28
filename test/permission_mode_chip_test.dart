import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/permission_mode_chip.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

/// Chip quyền trong khung chat: một widget dùng cho cả Claude và agy.
class FakeModeRepo implements PermissionModeRepository {
  FakeModeRepo({required this.fullAccess, this.editable = true});

  bool fullAccess;
  final bool editable;
  String? saveError;
  final saves = <String>[];

  @override
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  }) async => PermissionModeState(fullAccess: fullAccess, editable: editable);

  @override
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  }) async {
    saves.add('$provider:${fullAccess ? 'full' : 'ask'}');
    if (saveError != null) return saveError;
    this.fullAccess = fullAccess;
    return null;
  }
}

void main() {
  Future<void> pump(
    WidgetTester tester,
    FakeModeRepo repo, {
    String provider = 'claude',
  }) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: Center(
            child: PermissionModeChip(
              serverAddress: '192.168.1.5',
              provider: provider,
              repository: repo,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  test('permissionProviderOf nhận biết Claude, agy và Codex', () {
    expect(permissionProviderOf('claude-cli:claude-haiku-5-5-low'), 'claude');
    expect(permissionProviderOf('agy:gemini-4-argon-low'), 'agy');
    expect(permissionProviderOf('codex:gpt-6.3-astra-high'), 'codex');
    expect(permissionProviderOf('unknown:model'), isNull);
  });

  testWidgets('hiện "Hỏi" khi tắt toàn quyền', (tester) async {
    await pump(tester, FakeModeRepo(fullAccess: false));
    expect(find.byTooltip('Quyền dùng tool: Hỏi'), findsOneWidget);
  });

  testWidgets('hiện "Toàn quyền" khi bật toàn quyền', (tester) async {
    await pump(tester, FakeModeRepo(fullAccess: true));
    expect(find.byTooltip('Quyền dùng tool: Toàn quyền'), findsOneWidget);
  });

  testWidgets('chọn Toàn quyền: lưu rồi đọc lại, nhãn đổi theo máy chủ', (
    tester,
  ) async {
    final repo = FakeModeRepo(fullAccess: false);
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('permission-mode-chip-claude')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('permission-mode-full')));
    await tester.pumpAndSettle();
    expect(repo.saves, ['claude:full']);
    expect(find.byTooltip('Quyền dùng tool: Toàn quyền'), findsOneWidget);
  });

  testWidgets('máy chủ từ chối lưu: giữ nhãn cũ và báo lỗi', (tester) async {
    final repo = FakeModeRepo(fullAccess: false)
      ..saveError = 'Không lưu được chế độ quyền';
    await pump(tester, repo);
    await tester.tap(find.byKey(const Key('permission-mode-chip-claude')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('permission-mode-full')));
    await tester.pumpAndSettle();
    expect(find.text('Không lưu được chế độ quyền'), findsOneWidget);
    expect(find.byTooltip('Quyền dùng tool: Hỏi'), findsOneWidget);
  });

  testWidgets('agy chỉ đọc: không mở được menu đổi quyền', (tester) async {
    await pump(
      tester,
      FakeModeRepo(fullAccess: true, editable: false),
      provider: 'agy',
    );
    expect(find.byTooltip('Quyền agy chỉ đọc (Toàn quyền)'), findsOneWidget);
    expect(find.byKey(const Key('permission-mode-chip-agy')), findsOneWidget);
    await tester.tap(find.byKey(const Key('permission-mode-chip-agy')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('permission-mode-full')), findsNothing);
  });

  testWidgets('chip chỉ có biểu tượng, không có chữ', (tester) async {
    await pump(tester, FakeModeRepo(fullAccess: false));
    expect(find.byKey(const Key('permission-mode-icon')), findsOneWidget);
    expect(find.text('Hỏi'), findsNothing);
  });

  testWidgets('agy chỉnh được (cài đặt toàn cục): chọn Hỏi thì lưu agy:ask', (
    tester,
  ) async {
    final repo = FakeModeRepo(fullAccess: true);
    await pump(tester, repo, provider: 'agy');
    await tester.tap(find.byKey(const Key('permission-mode-chip-agy')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('permission-mode-ask')));
    await tester.pumpAndSettle();
    expect(repo.saves, ['agy:ask']);
    expect(
      find.byTooltip(
        'Quyền agy (cài đặt toàn cục, dùng chung với Antigravity IDE): Hỏi',
      ),
      findsOneWidget,
    );
  });
}
