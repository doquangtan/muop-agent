import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';
import 'package:muop_agent/features/desktop/presentation/desktop_policy_section.dart';

class FakeDesktopRepository implements DesktopRepository {
  FakeDesktopRepository({
    required this.status,
    PointerPolicy? policy,
    this.policyError = '',
  }) : policy = policy ?? status.pointerPolicy;

  DesktopStatus status;
  PointerPolicy policy;
  String policyError;

  int fetchStatusCount = 0;
  int fetchPolicyCount = 0;
  int enableA11yCount = 0;
  final List<String> fetchedAddresses = [];
  final List<PointerPolicy> savedPolicies = [];

  Completer<DesktopActionOutcome>? saveGate;
  Completer<DesktopActionOutcome>? enableA11yGate;
  Object? saveException;
  DesktopActionOutcome? nextSaveOutcome;
  DesktopActionOutcome? nextEnableA11yOutcome;

  final StreamController<DesktopPolicyEvent> _events =
      StreamController<DesktopPolicyEvent>.broadcast();

  void emitPolicyEvent(DesktopPolicyEvent event) => _events.add(event);

  Future<void> close() => _events.close();

  @override
  Stream<DesktopPolicyEvent> get policyEvents => _events.stream;

  @override
  Future<DesktopStatus> fetchStatus(String serverAddress) async {
    fetchStatusCount++;
    fetchedAddresses.add(serverAddress);
    return status;
  }

  @override
  Future<DesktopActionOutcome> fetchPolicy(String serverAddress) async {
    fetchPolicyCount++;
    if (policyError.isNotEmpty) {
      return DesktopActionOutcome.failure(policyError);
    }
    return DesktopActionOutcome(ok: true, policy: policy);
  }

  @override
  Future<DesktopActionOutcome> savePolicy(
    String serverAddress,
    PointerPolicy next,
  ) async {
    savedPolicies.add(next);
    if (saveGate != null) {
      return saveGate!.future;
    }
    if (saveException != null) {
      final err = saveException!;
      saveException = null;
      throw err;
    }
    if (nextSaveOutcome != null) {
      final out = nextSaveOutcome!;
      nextSaveOutcome = null;
      return out;
    }
    policy = next;
    status = DesktopStatus(
      ok: status.ok,
      supported: status.supported,
      session: status.session,
      a11yEnabled: status.a11yEnabled,
      capabilities: status.capabilities,
      pointerEventsLast10Min: status.pointerEventsLast10Min,
      pointerPolicy: next,
      hints: status.hints,
    );
    return DesktopActionOutcome(ok: true, policy: next);
  }

  @override
  Future<DesktopActionOutcome> enableA11y(String serverAddress) async {
    enableA11yCount++;
    if (enableA11yGate != null) {
      return enableA11yGate!.future;
    }
    if (nextEnableA11yOutcome != null) {
      final out = nextEnableA11yOutcome!;
      nextEnableA11yOutcome = null;
      return out;
    }
    status = DesktopStatus(
      ok: status.ok,
      supported: status.supported,
      session: status.session,
      a11yEnabled: true,
      capabilities: status.capabilities,
      pointerEventsLast10Min: status.pointerEventsLast10Min,
      pointerPolicy: policy,
      hints: status.hints,
    );
    return const DesktopActionOutcome(ok: true, a11yEnabled: true);
  }

  @override
  Future<DesktopAppsResult> fetchApps(
    String serverAddress, {
    bool onlyWithWindows = true,
  }) => throw UnimplementedError();

  @override
  Future<DesktopTreeResult> fetchTree(
    String serverAddress, {
    String? ref,
    String? app,
    String? window,
    int maxDepth = 4,
    int maxNodes = 200,
    bool interactiveOnly = true,
  }) => throw UnimplementedError();

  @override
  Future<DesktopTreeResult> findNodes(
    String serverAddress, {
    String? app,
    String? window,
    String? role,
    String? name,
    String? nameContains,
    String? text,
    int limit = 30,
  }) => throw UnimplementedError();

  @override
  Future<DesktopActResult> act(
    String serverAddress, {
    required String ref,
    required String action,
    Object? value,
  }) => throw UnimplementedError();

  @override
  Future<DesktopTextResult> textOp(
    String serverAddress, {
    required String ref,
    required String op,
    String? text,
    int? position,
  }) => throw UnimplementedError();

  @override
  Future<DesktopActionOutcome> launchApp(
    String serverAddress, {
    required String app,
    List<String> args = const [],
  }) => throw UnimplementedError();

  @override
  Future<DesktopActionOutcome> openTarget(
    String serverAddress, {
    required String target,
  }) => throw UnimplementedError();

  @override
  Future<DesktopMediaResult> mediaOp(
    String serverAddress, {
    required String op,
    String? player,
  }) => throw UnimplementedError();
}

DesktopStatus linuxStatus({
  String session = 'wayland',
  bool a11yEnabled = true,
  int pointerEventsLast10Min = 3,
  PointerPolicy pointerPolicy = PointerPolicy.allow,
}) => DesktopStatus(
  ok: true,
  supported: true,
  session: session,
  a11yEnabled: a11yEnabled,
  capabilities: const ['atspi', 'gio', 'zenity'],
  pointerEventsLast10Min: pointerEventsLast10Min,
  pointerPolicy: pointerPolicy,
);

Future<void> pumpSection(
  WidgetTester tester,
  FakeDesktopRepository repo, {
  String serverAddress = 'localhost:8787',
  bool disableAnimations = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark().copyWith(
        extensions: const [AppStatusColors.dark],
      ),
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: disableAnimations),
        child: Scaffold(
          body: SingleChildScrollView(
            child: DesktopPolicySection(
              serverAddress: serverAddress,
              repository: repo,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  testWidgets(
    'tải trạng thái ban đầu (allow), hiện đủ phiên, bộ đếm chuột, AT-SPI và 2 lựa chọn',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: linuxStatus(
          session: 'wayland',
          a11yEnabled: true,
          pointerEventsLast10Min: 4,
          pointerPolicy: PointerPolicy.allow,
        ),
      );
      addTearDown(repo.close);

      await pumpSection(tester, repo);

      expect(repo.fetchStatusCount, 1);
      expect(repo.fetchPolicyCount, 1);
      expect(find.byKey(const ValueKey('desktop-policy-card')), findsOneWidget);
      expect(
        find.text('Điều khiển Desktop & Chính sách chuột'),
        findsOneWidget,
      );
      expect(find.text('Phiên: Wayland'), findsOneWidget);
      expect(find.text('Chuột 10 phút qua: 4'), findsOneWidget);
      expect(find.text('AT-SPI: Đang bật'), findsOneWidget);
      expect(find.byKey(const ValueKey('desktop-a11y-enable')), findsNothing);

      expect(find.text('Cho phép dùng chuột'), findsWidgets);
      expect(find.text('Không cho dùng chuột'), findsOneWidget);

      expect(
        find.byKey(const ValueKey('desktop-policy-radio-allow-true')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('desktop-policy-radio-deny-false')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('desktop-policy-active-allow')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'chuyển deny -> allow: hiện bận ngay 1 frame, khóa chọn, không đổi lạc quan, đối soát GET sau khi lưu',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: linuxStatus(pointerPolicy: PointerPolicy.deny),
      );
      addTearDown(repo.close);
      final gate = Completer<DesktopActionOutcome>();
      repo.saveGate = gate;

      await pumpSection(tester, repo);
      final statusCallsBefore = repo.fetchStatusCount;
      final policyCallsBefore = repo.fetchPolicyCount;

      // Bấm chọn "Cho phép dùng chuột"
      await tester.tap(
        find.byKey(const ValueKey('desktop-policy-option-allow')),
      );
      await tester.pump();

      // Ngay trong 1 frame: hiện ThrottledSpinner + "Đang lưu chính sách..."
      expect(find.text('Đang lưu chính sách...'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsWidgets);

      // KHÔNG cập nhật lạc quan: deny vẫn đang được chọn
      expect(
        find.byKey(const ValueKey('desktop-policy-radio-deny-true')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('desktop-policy-active-deny')),
        findsOneWidget,
      );

      // Khóa nút chọn chống bấm đúp: bấm lại vào allow lúc này không gửi yêu cầu thứ 2
      await tester.tap(
        find.byKey(const ValueKey('desktop-policy-option-allow')),
      );
      await tester.pump();
      expect(repo.savedPolicies, [PointerPolicy.allow]);

      // Máy chủ xác nhận lưu allow; trạng thái GET trả về allow
      repo.policy = PointerPolicy.allow;
      repo.status = linuxStatus(
        pointerPolicy: PointerPolicy.allow,
        pointerEventsLast10Min: 5,
      );
      gate.complete(
        const DesktopActionOutcome(ok: true, policy: PointerPolicy.allow),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Đã đối soát cả fetchPolicy và fetchStatus
      expect(repo.fetchStatusCount, greaterThan(statusCallsBefore));
      expect(repo.fetchPolicyCount, greaterThan(policyCallsBefore));

      // Trạng thái bận tắt, hiển thị chuyển sang allow
      expect(find.text('Đang lưu chính sách...'), findsNothing);
      expect(
        find.byKey(const ValueKey('desktop-policy-radio-allow-true')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('desktop-policy-active-allow')),
        findsOneWidget,
      );
      expect(find.text('Chuột 10 phút qua: 5'), findsOneWidget);
    },
  );

  testWidgets('chuyển sang deny: gọi savePolicy(deny) và đối soát GET', (
    tester,
  ) async {
    final repo = FakeDesktopRepository(
      status: linuxStatus(pointerPolicy: PointerPolicy.allow),
    );
    addTearDown(repo.close);

    await pumpSection(tester, repo);
    final statusCallsBefore = repo.fetchStatusCount;
    final policyCallsBefore = repo.fetchPolicyCount;

    await tester.tap(find.byKey(const ValueKey('desktop-policy-option-deny')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(repo.savedPolicies, [PointerPolicy.deny]);
    expect(repo.fetchStatusCount, greaterThan(statusCallsBefore));
    expect(repo.fetchPolicyCount, greaterThan(policyCallsBefore));
    expect(
      find.byKey(const ValueKey('desktop-policy-radio-deny-true')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('desktop-policy-active-deny')),
      findsOneWidget,
    );
  });

  testWidgets(
    'lỗi khi lưu chính sách: tắt trạng thái bận, báo lỗi tiếng Việt rõ ràng và đối soát trạng thái thật',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: linuxStatus(pointerPolicy: PointerPolicy.allow),
      );
      addTearDown(repo.close);
      repo.nextSaveOutcome = const DesktopActionOutcome(
        ok: false,
        error: 'Vai trò viewer không được phép điều khiển desktop.',
      );

      await pumpSection(tester, repo);
      final policyCallsBefore = repo.fetchPolicyCount;

      await tester.tap(
        find.byKey(const ValueKey('desktop-policy-option-deny')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Không kẹt trạng thái bận
      expect(find.text('Đang lưu chính sách...'), findsNothing);
      expect(find.byType(ThrottledSpinner), findsNothing);
      // Hiện lỗi tiếng Việt tại chỗ
      expect(
        find.byKey(const ValueKey('desktop-policy-action-error')),
        findsOneWidget,
      );
      expect(
        find.text('Vai trò viewer không được phép điều khiển desktop.'),
        findsOneWidget,
      );
      // Đã đối soát GET và vẫn giữ đúng trạng thái thật trên server (allow)
      expect(repo.fetchPolicyCount, greaterThan(policyCallsBefore));
      expect(
        find.byKey(const ValueKey('desktop-policy-radio-allow-true')),
        findsOneWidget,
      );

      // Có thể thử lại ngay sau khi hết lỗi
      await tester.tap(
        find.byKey(const ValueKey('desktop-policy-option-deny')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('desktop-policy-action-error')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('desktop-policy-radio-deny-true')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'nút Bật trợ năng AT-SPI: hiện trạng thái bận, đối soát GET và thu gọn khi đã bật',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: linuxStatus(session: 'x11', a11yEnabled: false),
      );
      addTearDown(repo.close);
      final gate = Completer<DesktopActionOutcome>();
      repo.enableA11yGate = gate;

      await pumpSection(tester, repo);

      expect(find.text('Phiên: X11'), findsOneWidget);
      expect(find.text('AT-SPI: Chưa bật'), findsOneWidget);
      expect(find.byKey(const ValueKey('desktop-a11y-enable')), findsOneWidget);

      final statusCallsBefore = repo.fetchStatusCount;

      await tester.tap(find.byKey(const ValueKey('desktop-a11y-enable')));
      await tester.pump();

      // Phản hồi bận ngay 1 frame và khóa nút
      expect(find.text('Đang bật trợ năng...'), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('desktop-a11y-enable')),
      );
      expect(btn.onPressed, isNull);
      expect(repo.enableA11yCount, 1);

      // Máy chủ xác nhận đã bật trợ năng
      repo.status = linuxStatus(session: 'x11', a11yEnabled: true);
      gate.complete(const DesktopActionOutcome(ok: true, a11yEnabled: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(repo.fetchStatusCount, greaterThan(statusCallsBefore));
      expect(find.text('Đang bật trợ năng...'), findsNothing);
      expect(find.text('AT-SPI: Đang bật'), findsOneWidget);
      expect(find.byKey(const ValueKey('desktop-a11y-enable')), findsNothing);
    },
  );

  testWidgets(
    'máy chủ không hỗ trợ (supported == false): thu gọn sạch, không báo lỗi giả',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: const DesktopStatus(ok: true, supported: false),
      );
      addTearDown(repo.close);

      await pumpSection(tester, repo);

      expect(find.byKey(const ValueKey('desktop-policy-card')), findsNothing);
      expect(find.text('Điều khiển Desktop & Chính sách chuột'), findsNothing);
      expect(
        find.byKey(const ValueKey('desktop-policy-load-error')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'máy chủ trả lỗi guard chưa hỗ trợ (macOS): thu gọn sạch, không báo lỗi giả',
    (tester) async {
      final repo = FakeDesktopRepository(
        status: const DesktopStatus(
          ok: false,
          supported: false,
          error: 'Điều khiển desktop chưa hỗ trợ trên hệ điều hành này',
        ),
        policyError: 'Điều khiển desktop chưa hỗ trợ trên hệ điều hành này',
      );
      addTearDown(repo.close);

      await pumpSection(tester, repo);

      expect(find.byKey(const ValueKey('desktop-policy-card')), findsNothing);
      expect(
        find.byKey(const ValueKey('desktop-policy-load-error')),
        findsNothing,
      );
    },
  );

  testWidgets('đồng bộ realtime qua policyEvents và tải lại khi đổi máy chủ', (
    tester,
  ) async {
    final repo = FakeDesktopRepository(
      status: linuxStatus(
        pointerPolicy: PointerPolicy.deny,
        pointerEventsLast10Min: 1,
      ),
    );
    addTearDown(repo.close);

    await pumpSection(
      tester,
      repo,
      serverAddress: 'localhost:8787',
      disableAnimations: true,
    );

    // Nhận sự kiện realtime từ máy/tab khác
    repo.emitPolicyEvent(
      const DesktopPolicyEvent(
        policy: PointerPolicy.allow,
        pointerEventsLast10Min: 7,
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('desktop-policy-radio-allow-true')),
      findsOneWidget,
    );
    expect(find.text('Chuột 10 phút qua: 7'), findsOneWidget);

    // Đổi serverAddress -> tải lại từ máy chủ mới
    repo.policy = PointerPolicy.deny;
    repo.status = linuxStatus(
      pointerPolicy: PointerPolicy.deny,
      pointerEventsLast10Min: 0,
    );
    await pumpSection(
      tester,
      repo,
      serverAddress: '192.168.1.50:8787',
      disableAnimations: true,
    );

    expect(repo.fetchedAddresses, contains('192.168.1.50:8787'));
    expect(
      find.byKey(const ValueKey('desktop-policy-radio-deny-true')),
      findsOneWidget,
    );
  });
}
