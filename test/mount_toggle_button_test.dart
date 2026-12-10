import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';
import 'package:muop_agent/features/fsmount/presentation/mount_toggle_button.dart';

Future<void> _pump(
  WidgetTester tester, {
  required MountState state,
  bool busy = false,
  bool enabled = true,
  String disabledReason = '',
  VoidCallback? onPressed,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      home: Scaffold(
        body: Center(
          child: MountToggleButton(
            state: state,
            busy: busy,
            enabled: enabled,
            disabledReason: disabledReason,
            onPressed: onPressed ?? () {},
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('chưa gắn: icon đám mây gạch chéo, nhãn nói rõ sẽ mount', (tester) async {
    await _pump(tester, state: MountState.unmounted);
    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    expect(find.byTooltip('Mount project này (chưa gắn)'), findsOneWidget);
  });

  testWidgets('đang mount: icon đã gắn, nhãn nói rõ bấm để gỡ', (tester) async {
    await _pump(tester, state: MountState.mounted);
    expect(find.byIcon(Icons.cloud_done_outlined), findsOneWidget);
    expect(find.byTooltip('Đang mount. Bấm để gỡ mount'), findsOneWidget);
  });

  testWidgets('mất kết nối: icon đồng bộ cảnh báo, nhãn nói rõ tình trạng', (tester) async {
    await _pump(tester, state: MountState.disconnected);
    expect(find.byIcon(Icons.cloud_sync_outlined), findsOneWidget);
    expect(find.byTooltip('Máy gốc mất kết nối. Bấm để gỡ mount'), findsOneWidget);
  });

  testWidgets('bấm khi đang rảnh thì gọi callback', (tester) async {
    var taps = 0;
    await _pump(tester, state: MountState.unmounted, onPressed: () => taps++);
    await tester.tap(find.byKey(const Key('mount-toggle')));
    await tester.pump();
    expect(taps, 1);
  });

  testWidgets('đang xử lý: hiện spinner, khóa nút, không gọi callback', (tester) async {
    var taps = 0;
    await _pump(
      tester,
      state: MountState.unmounted,
      busy: true,
      onPressed: () => taps++,
    );
    expect(find.byType(ThrottledSpinner), findsOneWidget);
    expect(find.byTooltip('Đang xử lý…'), findsOneWidget);
    await tester.tap(find.byKey(const Key('mount-toggle')), warnIfMissed: false);
    await tester.pump();
    expect(taps, 0);
  });

  testWidgets('không thao tác được (máy phụ chưa kết nối): khóa và hiện lý do', (tester) async {
    var taps = 0;
    await _pump(
      tester,
      state: MountState.unmounted,
      enabled: false,
      disabledReason: 'Máy phụ chưa kết nối',
      onPressed: () => taps++,
    );
    expect(find.byTooltip('Máy phụ chưa kết nối'), findsOneWidget);
    await tester.tap(find.byKey(const Key('mount-toggle')), warnIfMissed: false);
    await tester.pump();
    expect(taps, 0);
  });

  testWidgets('chuyển từ chưa gắn sang đang mount đổi icon tại chỗ', (tester) async {
    Future<void> build(MountState state) => tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF00897B),
          brightness: Brightness.light,
        ),
        home: Scaffold(
          body: Center(
            child: MountToggleButton(state: state, onPressed: () {}),
          ),
        ),
      ),
    );
    await build(MountState.unmounted);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    await build(MountState.mounted);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.cloud_done_outlined), findsOneWidget);
    expect(find.byIcon(Icons.cloud_off_outlined), findsNothing);
  });
}
