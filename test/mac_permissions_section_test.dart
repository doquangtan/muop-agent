import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_entities.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_repository.dart';
import 'package:muop_agent/features/permissions/presentation/mac_permissions_section.dart';

class FakePermissionsRepo implements MacPermissionsRepository {
  FakePermissionsRepo({required this.report, this.failFetch = false});

  MacPermissionsReport report;
  bool failFetch;
  int fetchCount = 0;
  final requested = <String>[];
  final opened = <String>[];

  /// Nếu đặt, `request` chờ completer này (mô phỏng hộp thoại đang mở)
  Completer<void>? requestGate;
  Object? requestError;

  @override
  Future<MacPermissionsReport> fetchStatus(String address) async {
    fetchCount++;
    if (failFetch) throw const MacPermissionsException('Không kết nối được');
    return report;
  }

  @override
  Future<void> request(String address, String id) async {
    requested.add(id);
    if (requestGate != null) await requestGate!.future;
    if (requestError != null) throw requestError!;
  }

  @override
  Future<void> open(String address, String id) async {
    opened.add(id);
  }
}

MacPermissionsReport macReport({bool screen = true, bool access = false}) =>
    MacPermissionsReport(
      supported: true,
      platform: 'macos',
      items: [
        MacPermissionItem(
          id: 'screenRecording',
          label: 'Ghi màn hình',
          hint: 'h1',
          granted: screen,
          canRequest: true,
        ),
        MacPermissionItem(
          id: 'accessibility',
          label: 'Trợ năng',
          hint: 'h2',
          granted: access,
          canRequest: true,
        ),
        const MacPermissionItem(
          id: 'fullDisk',
          label: 'Truy cập toàn bộ đĩa',
          hint: 'h3',
          granted: false,
          canRequest: false,
        ),
      ],
    );

Future<void> pumpSection(WidgetTester tester, FakePermissionsRepo repo) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark().copyWith(
        extensions: const [AppStatusColors.dark],
      ),
      home: Scaffold(
        body: SingleChildScrollView(
          child: MacPermissionsSection(
            serverAddress: 'localhost:8787',
            repository: repo,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  testWidgets('máy không phải macOS: card ẩn hoàn toàn', (tester) async {
    final repo = FakePermissionsRepo(
      report: const MacPermissionsReport(
        supported: false,
        platform: 'linux',
        items: [],
      ),
    );
    await pumpSection(tester, repo);

    expect(find.byKey(const ValueKey('mac-permissions-card')), findsNothing);
    expect(find.text('Quyền macOS'), findsNothing);
  });

  testWidgets('hiện trạng thái từng quyền và nút đúng theo canRequest', (
    tester,
  ) async {
    final repo = FakePermissionsRepo(report: macReport(screen: true));
    await pumpSection(tester, repo);

    expect(find.text('Ghi màn hình'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('perm-status-screenRecording-true')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('perm-status-accessibility-false')),
      findsOneWidget,
    );
    // Quyền đã cấp không có nút nào
    expect(
      find.byKey(const ValueKey('perm-request-screenRecording')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('perm-open-screenRecording')),
      findsNothing,
    );
    // Trợ năng: có cả hai nút
    expect(
      find.byKey(const ValueKey('perm-request-accessibility')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('perm-open-accessibility')),
      findsOneWidget,
    );
    // Toàn bộ đĩa: không có hộp thoại, chỉ có Mở Cài đặt
    expect(find.byKey(const ValueKey('perm-request-fullDisk')), findsNothing);
    expect(find.byKey(const ValueKey('perm-open-fullDisk')), findsOneWidget);
  });

  testWidgets('bấm Cấp quyền: hiện Đang yêu cầu, khóa nút, rồi đối soát GET', (
    tester,
  ) async {
    final repo = FakePermissionsRepo(report: macReport(access: false))
      ..requestGate = Completer<void>();
    await pumpSection(tester, repo);
    final loadsBefore = repo.fetchCount;

    await tester.tap(find.byKey(const ValueKey('perm-request-accessibility')));
    await tester.pump();

    // Trạng thái bận ngay, trước khi máy chủ trả lời
    expect(find.text('Đang yêu cầu…'), findsOneWidget);
    final busyButton = tester.widget<FilledButton>(
      find.byKey(const ValueKey('perm-request-accessibility')),
    );
    expect(busyButton.onPressed, isNull);
    expect(repo.requested, ['accessibility']);

    // Người dùng cấp quyền trong hộp thoại: server trả lời, trạng thái thật đổi
    repo.report = macReport(access: true);
    repo.requestGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('Đang yêu cầu…'), findsNothing);
    expect(
      repo.fetchCount,
      greaterThan(loadsBefore),
      reason: 'phải đối soát bằng GET sau thao tác',
    );
    expect(
      find.byKey(const ValueKey('perm-status-accessibility-true')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('perm-request-accessibility')),
      findsNothing,
    );
  });

  testWidgets('bấm Mở Cài đặt gọi đúng quyền', (tester) async {
    final repo = FakePermissionsRepo(report: macReport());
    await pumpSection(tester, repo);

    await tester.tap(find.byKey(const ValueKey('perm-open-fullDisk')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(repo.opened, ['fullDisk']);
    expect(repo.requested, isEmpty);
  });

  testWidgets('lỗi khi yêu cầu quyền: báo lỗi rõ, không kẹt trạng thái bận', (
    tester,
  ) async {
    final repo = FakePermissionsRepo(report: macReport(access: false))
      ..requestError = const MacPermissionsException(
        'Quyền này không có hộp thoại',
      );
    await pumpSection(tester, repo);

    await tester.tap(find.byKey(const ValueKey('perm-request-accessibility')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const ValueKey('mac-permissions-error')), findsOneWidget);
    expect(find.text('Quyền này không có hộp thoại'), findsOneWidget);
    expect(find.text('Đang yêu cầu…'), findsNothing);
    final button = tester.widget<FilledButton>(
      find.byKey(const ValueKey('perm-request-accessibility')),
    );
    expect(button.onPressed, isNotNull);
  });

  testWidgets('không lấy được trạng thái: báo lỗi và cho Kiểm tra lại', (
    tester,
  ) async {
    final repo = FakePermissionsRepo(report: macReport(), failFetch: true);
    await pumpSection(tester, repo);

    expect(
      find.byKey(const ValueKey('mac-permissions-load-error')),
      findsOneWidget,
    );
    expect(
      find.textContaining('Không lấy được trạng thái quyền'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('mac-permissions-refresh')),
      findsOneWidget,
    );
  });
}
