import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/features/processes/presentation/process_screen.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';

/// Chỉ cần danh sách máy; các hàm khác của repository không được gọi trong test này
class _FakeSsh implements SshRepository {
  _FakeSsh(this.hosts);

  final List<SshHost> hosts;

  @override
  Future<List<SshHost>> fetchSshHosts(String address) async => hosts;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('desktop: chạm máy mở tiến trình vào vùng chính, không push màn hình mới', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final opened = <Widget>[];
    var routesPushed = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        navigatorObservers: [_CountingObserver(() => routesPushed++)],
        home: PanelScope(
          open: (page) async => opened.add(page),
          close: () {},
          child: ProcessHostsScreenView(
            serverAddress: 'http://127.0.0.1:8787',
            ssh: _FakeSsh(const [
              SshHost(
                id: 8,
                name: 'Máy này',
                host: '127.0.0.1',
                port: 22,
                username: 'john',
                authType: 'local',
                hasPassword: true,
                hasKey: false,
                builtin: true,
              ),
            ]),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final routesBefore = routesPushed;
    await tester.tap(find.byKey(const ValueKey('process-host-8')));
    await tester.pump();

    expect(opened, hasLength(1));
    final page = opened.single as ProcessScreen;
    expect(page.hostId, 8);
    expect(page.hostName, 'Máy này');
    expect(routesPushed, routesBefore, reason: 'không đẩy route toàn màn hình');
  });
}

class _CountingObserver extends NavigatorObserver {
  _CountingObserver(this.onPush);

  final void Function() onPush;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => onPush();
}
