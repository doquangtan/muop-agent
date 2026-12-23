import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/bridge/domain/bridge_repository.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/screen/presentation/desktop_hybrid_panel.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';

class _FakeDesktopRepository implements DesktopRepository {
  _FakeDesktopRepository({DesktopStatus? status, List<DesktopApp>? apps})
    : status =
          status ??
          const DesktopStatus(
            ok: true,
            supported: true,
            session: 'wayland',
            a11yEnabled: true,
            capabilities: ['atspi', 'gio', 'mpris'],
            pointerPolicy: PointerPolicy.allow,
          ),
      apps =
          apps ??
          const [
            DesktopApp(
              ref: 'app-firefox',
              name: 'Firefox',
              pid: 1001,
              windows: [
                DesktopWindow(ref: 'win-1', title: 'Trang chủ', focused: true),
              ],
            ),
            DesktopApp(
              ref: 'app-files',
              name: 'Files',
              pid: 1002,
              windows: [
                DesktopWindow(ref: 'win-2', title: 'Home', focused: false),
              ],
            ),
          ];

  DesktopStatus status;
  List<DesktopApp> apps;
  PointerPolicy policy = PointerPolicy.allow;

  final List<String> fetchedStatusAddresses = [];
  final List<String> fetchedAppsAddresses = [];
  final List<Map<String, Object?>> treeCalls = [];
  final List<Map<String, Object?>> findCalls = [];
  final List<Map<String, Object?>> actCalls = [];
  final List<Map<String, Object?>> textCalls = [];
  final List<Map<String, Object?>> launchCalls = [];
  final List<Map<String, Object?>> openCalls = [];
  final List<Map<String, Object?>> mediaCalls = [];
  final List<PointerPolicy> savePolicyCalls = [];
  int fetchPolicyCalls = 0;

  Future<DesktopStatus> Function(String addr)? onFetchStatus;
  Future<DesktopActionOutcome> Function(String addr)? onEnableA11y;
  Future<DesktopAppsResult> Function(String addr, bool onlyWithWindows)?
  onFetchApps;
  Future<DesktopTreeResult> Function(
    String addr, {
    String? ref,
    String? app,
    String? window,
    int maxDepth,
    int maxNodes,
    bool interactiveOnly,
  })?
  onFetchTree;
  Future<DesktopTreeResult> Function(
    String addr, {
    String? app,
    String? nameContains,
    String? text,
    int limit,
  })?
  onFindNodes;
  Future<DesktopActResult> Function(
    String addr, {
    required String ref,
    required String action,
    Object? value,
  })?
  onAct;
  Future<DesktopTextResult> Function(
    String addr, {
    required String ref,
    required String op,
    String? text,
    int? position,
  })?
  onTextOp;
  Future<DesktopActionOutcome> Function(String addr, String app)? onLaunchApp;
  Future<DesktopActionOutcome> Function(String addr, String target)?
  onOpenTarget;
  Future<DesktopMediaResult> Function(
    String addr, {
    required String op,
    String? player,
  })?
  onMediaOp;
  Future<DesktopActionOutcome> Function(String addr)? onFetchPolicy;
  Future<DesktopActionOutcome> Function(String addr, PointerPolicy policy)?
  onSavePolicy;

  final StreamController<DesktopPolicyEvent> _policyCtrl =
      StreamController<DesktopPolicyEvent>.broadcast();

  void pushPolicyEvent(PointerPolicy p) {
    policy = p;
    _policyCtrl.add(DesktopPolicyEvent(policy: p));
  }

  void dispose() {
    if (!_policyCtrl.isClosed) _policyCtrl.close();
  }

  @override
  Stream<DesktopPolicyEvent> get policyEvents => _policyCtrl.stream;

  @override
  Future<DesktopStatus> fetchStatus(String serverAddress) async {
    fetchedStatusAddresses.add(serverAddress);
    if (onFetchStatus != null) return onFetchStatus!(serverAddress);
    return status;
  }

  @override
  Future<DesktopActionOutcome> enableA11y(String serverAddress) async {
    if (onEnableA11y != null) return onEnableA11y!(serverAddress);
    status = DesktopStatus(
      ok: true,
      supported: true,
      session: status.session,
      a11yEnabled: true,
      capabilities: status.capabilities,
      pointerPolicy: policy,
    );
    return const DesktopActionOutcome(ok: true, a11yEnabled: true);
  }

  @override
  Future<DesktopAppsResult> fetchApps(
    String serverAddress, {
    bool onlyWithWindows = true,
  }) async {
    fetchedAppsAddresses.add(serverAddress);
    if (onFetchApps != null) {
      return onFetchApps!(serverAddress, onlyWithWindows);
    }
    return DesktopAppsResult(ok: true, apps: apps);
  }

  @override
  Future<DesktopTreeResult> fetchTree(
    String serverAddress, {
    String? ref,
    String? app,
    String? window,
    int maxDepth = 4,
    int maxNodes = 200,
    bool interactiveOnly = true,
  }) async {
    treeCalls.add({
      'serverAddress': serverAddress,
      'ref': ref,
      'app': app,
      'window': window,
      'maxDepth': maxDepth,
      'maxNodes': maxNodes,
      'interactiveOnly': interactiveOnly,
    });
    if (onFetchTree != null) {
      return onFetchTree!(
        serverAddress,
        ref: ref,
        app: app,
        window: window,
        maxDepth: maxDepth,
        maxNodes: maxNodes,
        interactiveOnly: interactiveOnly,
      );
    }
    return const DesktopTreeResult(ok: true, nodes: []);
  }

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
  }) async {
    findCalls.add({
      'serverAddress': serverAddress,
      'app': app,
      'nameContains': nameContains,
      'text': text,
      'limit': limit,
    });
    if (onFindNodes != null) {
      return onFindNodes!(
        serverAddress,
        app: app,
        nameContains: nameContains,
        text: text,
        limit: limit,
      );
    }
    return const DesktopTreeResult(ok: true, nodes: []);
  }

  @override
  Future<DesktopActResult> act(
    String serverAddress, {
    required String ref,
    required String action,
    Object? value,
  }) async {
    actCalls.add({
      'serverAddress': serverAddress,
      'ref': ref,
      'action': action,
      'value': value,
    });
    if (onAct != null) {
      return onAct!(serverAddress, ref: ref, action: action, value: value);
    }
    return const DesktopActResult(ok: true, performed: true);
  }

  @override
  Future<DesktopTextResult> textOp(
    String serverAddress, {
    required String ref,
    required String op,
    String? text,
    int? position,
  }) async {
    textCalls.add({
      'serverAddress': serverAddress,
      'ref': ref,
      'op': op,
      'text': text,
      'position': position,
    });
    if (onTextOp != null) {
      return onTextOp!(
        serverAddress,
        ref: ref,
        op: op,
        text: text,
        position: position,
      );
    }
    return DesktopTextResult(ok: true, performed: true, text: text ?? '');
  }

  @override
  Future<DesktopActionOutcome> launchApp(
    String serverAddress, {
    required String app,
    List<String> args = const [],
  }) async {
    launchCalls.add({'serverAddress': serverAddress, 'app': app, 'args': args});
    if (onLaunchApp != null) return onLaunchApp!(serverAddress, app);
    return const DesktopActionOutcome(ok: true, pid: 4321);
  }

  @override
  Future<DesktopActionOutcome> openTarget(
    String serverAddress, {
    required String target,
  }) async {
    openCalls.add({'serverAddress': serverAddress, 'target': target});
    if (onOpenTarget != null) return onOpenTarget!(serverAddress, target);
    return const DesktopActionOutcome(ok: true);
  }

  @override
  Future<DesktopMediaResult> mediaOp(
    String serverAddress, {
    required String op,
    String? player,
  }) async {
    mediaCalls.add({
      'serverAddress': serverAddress,
      'op': op,
      'player': player,
    });
    if (onMediaOp != null) {
      return onMediaOp!(serverAddress, op: op, player: player);
    }
    if (op == 'list') {
      return const DesktopMediaResult(ok: true, players: ['spotify', 'vlc']);
    }
    return DesktopMediaResult(
      ok: true,
      player: player ?? 'spotify',
      status: op == 'pause' ? 'Paused' : 'Playing',
      title: 'Nhạc nhẹ',
    );
  }

  @override
  Future<DesktopActionOutcome> fetchPolicy(String serverAddress) async {
    fetchPolicyCalls++;
    if (onFetchPolicy != null) return onFetchPolicy!(serverAddress);
    return DesktopActionOutcome(ok: true, policy: policy);
  }

  @override
  Future<DesktopActionOutcome> savePolicy(
    String serverAddress,
    PointerPolicy nextPolicy,
  ) async {
    savePolicyCalls.add(nextPolicy);
    if (onSavePolicy != null) return onSavePolicy!(serverAddress, nextPolicy);
    policy = nextPolicy;
    return DesktopActionOutcome(ok: true, policy: nextPolicy);
  }
}

class _FakeScreenRepo implements ScreenRepository {
  _FakeScreenRepo({
    ScreenStatus initialStatus = const ScreenStatus(
      streaming: true,
      width: 1280,
      height: 720,
      controlAvailable: true,
    ),
    bool? initialRemote = true,
    this.onAuthorizePointer,
  }) : _current = initialStatus,
       _isRemote = initialRemote;

  final ScreenStatus _current;
  final bool? _isRemote;
  final List<String> localIps = const ['127.0.0.1', '192.168.1.50'];
  final Future<PointerAuthResult> Function(String reason)? onAuthorizePointer;

  final List<Map<String, dynamic>> sentInputs = [];
  final List<String> authorizeReasons = [];

  final StreamController<ScreenStatus> _statusCtrl =
      StreamController<ScreenStatus>.broadcast();
  final StreamController<bool> _remoteCtrl = StreamController<bool>.broadcast();
  final StreamController<ScreenFrame> _frameCtrl =
      StreamController<ScreenFrame>.broadcast();
  final StreamController<ScreenTileUpdate> _tileCtrl =
      StreamController<ScreenTileUpdate>.broadcast();
  final StreamController<PointerBlockedEvent> _blockedCtrl =
      StreamController<PointerBlockedEvent>.broadcast();

  void pushBlocked(PointerBlockedEvent event) {
    _blockedCtrl.add(event);
  }

  @override
  void dispose() {
    if (!_statusCtrl.isClosed) _statusCtrl.close();
    if (!_remoteCtrl.isClosed) _remoteCtrl.close();
    if (!_frameCtrl.isClosed) _frameCtrl.close();
    if (!_tileCtrl.isClosed) _tileCtrl.close();
    if (!_blockedCtrl.isClosed) _blockedCtrl.close();
  }

  @override
  ScreenStatus get current => _current;

  @override
  Stream<ScreenStatus> get statusStream => _statusCtrl.stream;

  @override
  bool? get isRemoteClient => _isRemote;

  @override
  Stream<bool> get remoteClientStream => _remoteCtrl.stream;

  @override
  void refresh() {}

  @override
  Future<List<String>> localIpAddresses() async => localIps;

  @override
  Stream<ScreenFrame> watchFrames() => _frameCtrl.stream;

  @override
  Stream<ScreenTileUpdate> watchTileStream() => _tileCtrl.stream;

  @override
  void sendInput(RemoteInputEvent event) => sentInputs.add(event.toJson());

  @override
  Future<ScreenStatus> enableControl() async => _current;

  @override
  Future<ScreenStatus> selectScreen(int index) async => _current;

  @override
  Future<ScreenWindowList> fetchWindows() async =>
      const ScreenWindowList(ok: true);

  @override
  Future<ScreenStatus> selectWindow(int id) async => _current;

  @override
  Future<ScreenStatus> reselectScreens() async => _current;

  @override
  Future<ScreenStatus> stopScreen() async => _current;

  @override
  Future<ScreenStatus> fetchStatus() async => _current;

  @override
  Future<PointerAuthResult> authorizePointer({String reason = ''}) async {
    authorizeReasons.add(reason);
    if (onAuthorizePointer != null) return onAuthorizePointer!(reason);
    return const PointerAuthResult(ok: true, policy: PointerPolicy.allow);
  }

  @override
  Stream<PointerBlockedEvent> get inputBlockedStream => _blockedCtrl.stream;

  @override
  String viewerUrl(String serverViewerUrl) => serverViewerUrl;
}

class _FakeBridgeRepo implements BridgeRepository {
  _FakeBridgeRepo({
    this.status = const BridgeStatus(url: '', connected: false, error: ''),
    this.hostname = '',
  });

  final BridgeStatus status;
  final String hostname;
  final StreamController<BridgeEvent> _events =
      StreamController<BridgeEvent>.broadcast();

  void dispose() {
    if (!_events.isClosed) _events.close();
  }

  @override
  Future<BridgeStatus> fetchStatus(String address) async => status;

  @override
  Future<PeerMeta> fetchPeerMeta(String address) async => PeerMeta(
    ok: hostname.isNotEmpty,
    hostname: hostname,
    models: const [],
    labels: const {},
    error: '',
  );

  @override
  Stream<BridgeEvent> watchEvents() => _events.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapPanel(
  DesktopRepository repo, {
  String serverAddress = '192.168.1.99:8787',
}) {
  return MaterialApp(
    theme: buildAppTheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF4C8DFF),
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: DesktopHybridPanel(
          serverAddress: serverAddress,
          repository: repo,
        ),
      ),
    ),
  );
}

Future<void> _tapScrollable(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    120,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
}

void main() {
  group('DesktopHybridPanel widget tests', () {
    testWidgets('macOS mở cài đặt Trợ năng rồi đối soát quyền', (tester) async {
      final repo = _FakeDesktopRepository(
        status: const DesktopStatus(
          ok: true,
          supported: true,
          session: 'macos',
          capabilities: ['axui'],
        ),
      );
      addTearDown(repo.dispose);
      final opened = Completer<DesktopActionOutcome>();
      repo.onEnableA11y = (_) => opened.future;
      await tester.pumpWidget(_wrapPanel(repo));
      await tester.pumpAndSettle();
      expect(find.textContaining('bật Muop Agents Server'), findsOneWidget);
      expect(
        find.byKey(const Key('hybrid-quick-actions-toggle')),
        findsNothing,
      );

      await tester.tap(find.byKey(const Key('hybrid-enable-a11y-btn')));
      await tester.pump();
      expect(find.text('Đang mở cài đặt…'), findsOneWidget);
      opened.complete(const DesktopActionOutcome(ok: true, a11yEnabled: false));
      await tester.pumpAndSettle();
      expect(repo.fetchedStatusAddresses, hasLength(2));
      expect(find.text('Mở Trợ năng trên Mac'), findsOneWidget);
      expect(find.textContaining('bật Muop Agents Server'), findsOneWidget);

      repo.status = const DesktopStatus(
        ok: true,
        supported: true,
        session: 'macos',
        capabilities: ['axui'],
        a11yEnabled: true,
      );
      await tester.tap(find.byKey(const Key('hybrid-reload-status-btn')));
      await tester.pumpAndSettle();
      await _tapScrollable(
        tester,
        find.byKey(const Key('hybrid-app-chip-app-firefox')),
      );
      await tester.pumpAndSettle();
      expect(repo.treeCalls.single['app'], 'app-firefox');
    });

    testWidgets(
      'tải apps, chọn app xem cây phần tử (interactiveOnly/maxDepth=4/maxNodes=150) và tìm phần tử',
      (tester) async {
        final repo = _FakeDesktopRepository();
        addTearDown(repo.dispose);

        repo.onFetchTree =
            (
              addr, {
              ref,
              app,
              window,
              maxDepth = 4,
              maxNodes = 200,
              interactiveOnly = true,
            }) async {
              return const DesktopTreeResult(
                ok: true,
                nodes: [
                  DesktopNode(
                    ref: 'btn-save',
                    role: 'push button',
                    name: 'Lưu tài liệu',
                    states: ['enabled', 'focused'],
                    actions: ['click'],
                  ),
                  DesktopNode(
                    ref: 'chk-auto',
                    role: 'check box',
                    name: 'Tự động lưu',
                    states: ['enabled', 'checked'],
                    actions: ['toggle'],
                  ),
                ],
              );
            };

        repo.onFindNodes = (addr, {app, nameContains, text, limit = 30}) async {
          return const DesktopTreeResult(
            ok: true,
            nodes: [
              DesktopNode(
                ref: 'entry-search',
                role: 'entry',
                name: 'Ô tìm kiếm',
                states: ['editable', 'showing'],
                text: 'Xin chào',
              ),
            ],
          );
        };

        await tester.pumpWidget(_wrapPanel(repo));
        await tester.pumpAndSettle();

        expect(find.text('Firefox'), findsOneWidget);
        expect(find.text('Files'), findsOneWidget);

        // Chọn app Firefox -> tự động gọi fetchTree với interactiveOnly=true, maxDepth=4, maxNodes=150
        await tester.tap(find.byKey(const Key('hybrid-app-chip-app-firefox')));
        await tester.pumpAndSettle();

        expect(repo.treeCalls, hasLength(1));
        expect(repo.treeCalls.first['app'], 'Firefox');
        expect(repo.treeCalls.first['interactiveOnly'], isTrue);
        expect(repo.treeCalls.first['maxDepth'], 4);
        expect(repo.treeCalls.first['maxNodes'], 150);

        expect(find.text('Lưu tài liệu'), findsOneWidget);
        expect(find.text('push button'), findsOneWidget);
        expect(find.text('Tự động lưu'), findsOneWidget);

        // Tìm nhanh phần tử trong app đang chọn
        await tester.enterText(
          find.byKey(const Key('hybrid-find-input')),
          'tìm kiếm',
        );
        await tester.tap(find.byKey(const Key('hybrid-find-btn')));
        await tester.pumpAndSettle();

        expect(repo.findCalls, hasLength(1));
        expect(repo.findCalls.first['app'], 'Firefox');
        expect(repo.findCalls.first['nameContains'], 'tìm kiếm');
        expect(find.text('Ô tìm kiếm'), findsOneWidget);
        expect(find.text('Xin chào'), findsOneWidget);
      },
    );

    testWidgets(
      'bấm desk_act hiện trạng thái bận ngay trên đúng dòng đó, rồi cập nhật node và báo kết quả',
      (tester) async {
        final repo = _FakeDesktopRepository();
        addTearDown(repo.dispose);

        final actCompleter = Completer<DesktopActResult>();
        repo.onFetchTree =
            (
              addr, {
              ref,
              app,
              window,
              maxDepth = 4,
              maxNodes = 200,
              interactiveOnly = true,
            }) async {
              return const DesktopTreeResult(
                ok: true,
                nodes: [
                  DesktopNode(
                    ref: 'btn-run',
                    role: 'push button',
                    name: 'Chạy lệnh',
                    states: ['enabled'],
                    actions: ['press'],
                  ),
                ],
              );
            };
        repo.onAct = (addr, {required ref, required action, value}) =>
            actCompleter.future;

        await tester.pumpWidget(_wrapPanel(repo));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('hybrid-app-chip-app-firefox')));
        await tester.pumpAndSettle();

        // Bấm nút -> hiện spinner + nhãn bận ngay trước khi server trả lời
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-act-press-btn-run')),
        );
        await tester.pump();

        expect(
          find.byKey(const Key('hybrid-node-busy-btn-run')),
          findsOneWidget,
        );
        expect(find.text('Đang bấm…'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('hybrid-node-busy-btn-run')),
            matching: find.byType(ThrottledSpinner),
          ),
          findsOneWidget,
        );
        expect(repo.actCalls.single['action'], 'press');

        // Server trả về kết quả kèm trạng thái after mới
        actCompleter.complete(
          const DesktopActResult(
            ok: true,
            performed: true,
            after: DesktopNode(
              ref: 'btn-run',
              role: 'push button',
              name: 'Chạy lệnh',
              states: ['enabled', 'focused'],
              actions: ['press'],
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hybrid-node-busy-btn-run')), findsNothing);
        expect(find.text('Đã bấm "Chạy lệnh".'), findsOneWidget);
        expect(find.text('focused'), findsOneWidget);
      },
    );

    testWidgets(
      'nhập chữ tiếng Việt qua desk_text (set/get/clear) và che mật khẩu không cho đọc',
      (tester) async {
        final repo = _FakeDesktopRepository();
        addTearDown(repo.dispose);

        repo.onFetchTree =
            (
              addr, {
              ref,
              app,
              window,
              maxDepth = 4,
              maxNodes = 200,
              interactiveOnly = true,
            }) async {
              if (ref == 'field-note') {
                return const DesktopTreeResult(
                  ok: true,
                  nodes: [
                    DesktopNode(
                      ref: 'field-note',
                      role: 'entry',
                      name: 'Ghi chú',
                      states: ['editable'],
                      text: 'Xin chào Mướp',
                    ),
                  ],
                );
              }
              return const DesktopTreeResult(
                ok: true,
                nodes: [
                  DesktopNode(
                    ref: 'field-note',
                    role: 'entry',
                    name: 'Ghi chú',
                    states: ['editable'],
                    text: 'Nội dung cũ',
                  ),
                  DesktopNode(
                    ref: 'field-pass',
                    role: 'password text',
                    name: 'Mật khẩu',
                    states: ['editable'],
                    text: 'bí mật không được lộ',
                  ),
                ],
              );
            };

        repo.onTextOp =
            (addr, {required ref, required op, text, position}) async {
              if (op == 'get') {
                return const DesktopTextResult(
                  ok: true,
                  performed: true,
                  text: 'Nội dung từ máy chủ',
                );
              }
              return DesktopTextResult(
                ok: true,
                performed: true,
                text: text ?? '',
              );
            };

        await tester.pumpWidget(_wrapPanel(repo));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('hybrid-app-chip-app-firefox')));
        await tester.pumpAndSettle();

        // Trường mật khẩu KHÔNG được lộ text preview
        expect(find.text('bí mật không được lộ'), findsNothing);
        expect(find.textContaining('Trường mật khẩu'), findsOneWidget);

        // Mở nhập chữ cho ô Ghi chú
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-text-edit-toggle-field-note')),
        );
        await tester.pumpAndSettle();

        // Đọc (get)
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-text-get-field-note')),
        );
        await tester.pumpAndSettle();
        expect(repo.textCalls.last['op'], 'get');

        // Nhập văn bản tiếng Việt và gửi (set)
        await tester.enterText(
          find.byKey(const Key('hybrid-text-input-field-note')),
          'Xin chào Mướp',
        );
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-text-submit-field-note')),
        );
        await tester.pumpAndSettle();
        expect(repo.textCalls.last['op'], 'set');
        expect(repo.textCalls.last['text'], 'Xin chào Mướp');
        expect(
          find.text('Đã cập nhật văn bản không chiếm chuột.'),
          findsOneWidget,
        );

        // Mở nhập chữ cho ô mật khẩu -> obscureText == true và không có nút Đọc (get)
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-text-edit-toggle-field-pass')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('hybrid-text-get-field-pass')),
          findsNothing,
        );
        final passField = tester.widget<TextField>(
          find.byKey(const Key('hybrid-text-input-field-pass')),
        );
        expect(passField.obscureText, isTrue);
      },
    );

    testWidgets(
      'bảng Hybrid không có thanh chính sách chuột (chỉ chỉnh ở Cài đặt khi kết nối localhost)',
      (tester) async {
        final repo = _FakeDesktopRepository();
        addTearDown(repo.dispose);

        await tester.pumpWidget(_wrapPanel(repo));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hybrid-policy-bar')), findsNothing);
        expect(
          find.byKey(const Key('hybrid-policy-current-badge')),
          findsNothing,
        );
        expect(find.byKey(const Key('hybrid-policy-allow')), findsNothing);
        expect(find.byKey(const Key('hybrid-policy-deny')), findsNothing);
        expect(
          find.byKey(const Key('hybrid-policy-open-settings')),
          findsNothing,
        );
        expect(repo.savePolicyCalls, isEmpty);
      },
    );

    testWidgets(
      'AT-SPI tắt hiện cảnh báo + nút Bật trợ năng có spinner và đối soát; tác vụ nhanh mở app/URL/media hoạt động',
      (tester) async {
        final repo = _FakeDesktopRepository(
          status: const DesktopStatus(
            ok: true,
            supported: true,
            session: 'wayland',
            a11yEnabled: false,
            capabilities: ['atspi', 'gio', 'mpris'],
            pointerPolicy: PointerPolicy.allow,
          ),
        );
        addTearDown(repo.dispose);

        final a11yCompleter = Completer<DesktopActionOutcome>();
        repo.onEnableA11y = (_) => a11yCompleter.future;

        await tester.pumpWidget(_wrapPanel(repo));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hybrid-a11y-warning')), findsOneWidget);
        await tester.tap(find.byKey(const Key('hybrid-enable-a11y-btn')));
        await tester.pump();
        expect(find.text('Đang bật trợ năng…'), findsOneWidget);

        repo.status = const DesktopStatus(
          ok: true,
          supported: true,
          session: 'wayland',
          a11yEnabled: true,
          capabilities: ['atspi', 'gio', 'mpris'],
          pointerPolicy: PointerPolicy.allow,
        );
        a11yCompleter.complete(
          const DesktopActionOutcome(ok: true, a11yEnabled: true),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('hybrid-a11y-warning')), findsNothing);

        // Mở khu tác vụ nhanh: launch, open, media
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-quick-actions-toggle')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('hybrid-launch-input')),
          'Firefox',
        );
        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-launch-btn')),
        );
        await tester.pumpAndSettle();
        expect(repo.launchCalls.single['app'], 'Firefox');
        expect(find.textContaining('PID 4321'), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('hybrid-open-input')),
          'https://example.com',
        );
        await _tapScrollable(tester, find.byKey(const Key('hybrid-open-btn')));
        await tester.pumpAndSettle();
        expect(repo.openCalls.single['target'], 'https://example.com');

        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-media-list')),
        );
        await tester.pumpAndSettle();
        expect(find.text('spotify'), findsOneWidget);

        await _tapScrollable(
          tester,
          find.byKey(const Key('hybrid-media-play')),
        );
        await tester.pumpAndSettle();
        expect(repo.mediaCalls.any((c) => c['op'] == 'play'), isTrue);
        expect(find.textContaining('Nhạc nhẹ'), findsOneWidget);
      },
    );
  });

  group('ScreenStreamScreen Hybrid & Pointer policy integration', () {
    testWidgets(
      'authorizePointer trả deny: hiện bận ngay, KHÔNG bật chuột, hiện banner tiếng Việt + nút chuyển sang Hybrid',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final authCompleter = Completer<PointerAuthResult>();
        final screenRepo = _FakeScreenRepo(
          onAuthorizePointer: (_) => authCompleter.future,
        );
        addTearDown(screenRepo.dispose);

        final desktopRepo = _FakeDesktopRepository();
        addTearDown(desktopRepo.dispose);

        final bridgeRepo = _FakeBridgeRepo();
        addTearDown(bridgeRepo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(
                repository: screenRepo,
                bridgeRepository: bridgeRepo,
                desktopRepository: desktopRepo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Bấm bật điều khiển chuột -> hiện trạng thái bận ngay và khóa nút
        final toggleBtn = find.byKey(const Key('remote-control-toggle-btn'));
        await _tapScrollable(tester, toggleBtn);
        await tester.pump();

        expect(
          find.byTooltip('Đang kiểm tra chính sách chuột...'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-control-pointer-surface')),
          findsNothing,
        );

        // Server trả về deny -> không bật chuột, hiện banner lỗi + 2 nút hành động
        authCompleter.complete(
          const PointerAuthResult(
            ok: false,
            policy: PointerPolicy.deny,
            error: 'Chính sách hiện tại đang chặn chuột trên máy chủ.',
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('remote-control-pointer-surface')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('remote-pointer-denied-banner')),
          findsOneWidget,
        );
        expect(
          find.text('Chính sách hiện tại đang chặn chuột trên máy chủ.'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-switch-to-hybrid-btn')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('remote-open-settings-btn')),
          findsOneWidget,
        );

        // Bấm "Dùng chế độ không chiếm chuột" -> tự mở DesktopHybridPanel
        await _tapScrollable(
          tester,
          find.byKey(const Key('remote-switch-to-hybrid-btn')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('desktop-hybrid-panel')), findsOneWidget);
        expect(desktopRepo.fetchedAppsAddresses, contains('192.168.1.99:8787'));
      },
    );

    testWidgets(
      'nhận inputBlockedStream giữa chừng: tự tắt chuột, gửi release_all và hiện banner tiếng Việt',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.99:8787');

        final screenRepo = _FakeScreenRepo(
          onAuthorizePointer: (_) async =>
              const PointerAuthResult(ok: true, policy: PointerPolicy.allow),
        );
        addTearDown(screenRepo.dispose);

        final desktopRepo = _FakeDesktopRepository();
        addTearDown(desktopRepo.dispose);

        final bridgeRepo = _FakeBridgeRepo();
        addTearDown(bridgeRepo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(
                repository: screenRepo,
                bridgeRepository: bridgeRepo,
                desktopRepository: desktopRepo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _tapScrollable(
          tester,
          find.byKey(const Key('remote-control-toggle-btn')),
        );
        await tester.pumpAndSettle();

        expect(find.byTooltip('Đang điều khiển (Bấm để tắt)'), findsOneWidget);

        // Server bắn screen:input-blocked (hết hạn 10 phút hoặc đổi sang deny)
        screenRepo.pushBlocked(
          const PointerBlockedEvent(
            policy: PointerPolicy.deny,
            error: 'Chính sách đã chuyển sang Chặn chuột.',
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byTooltip('Đang điều khiển (Bấm để tắt)'), findsNothing);
        expect(
          screenRepo.sentInputs.any((e) => e['type'] == 'release_all'),
          isTrue,
        );
        expect(
          find.text('Chính sách đã chuyển sang Chặn chuột.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'nút Không chiếm chuột hoạt động ngay cả khi chưa có quyền RemoteDesktop và đổi đích theo Bridge',
      (tester) async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.read(serverAddressProvider.notifier).change('localhost:8787');

        final mainScreenRepo = _FakeScreenRepo(
          initialStatus: const ScreenStatus(
            streaming: true,
            controlAvailable: false,
            controlError: 'Chưa bật RemoteDesktop.',
          ),
          initialRemote: false,
        );
        addTearDown(mainScreenRepo.dispose);

        final peerScreenRepo = _FakeScreenRepo(
          initialStatus: const ScreenStatus(
            streaming: true,
            controlAvailable: false,
          ),
          initialRemote: true,
        );
        addTearDown(peerScreenRepo.dispose);

        final desktopRepo = _FakeDesktopRepository();
        addTearDown(desktopRepo.dispose);

        final bridgeRepo = _FakeBridgeRepo(
          status: const BridgeStatus(
            url: 'http://192.168.31.149:8787',
            connected: true,
            error: '',
          ),
          hostname: 'May-Cau-Noi',
        );
        addTearDown(bridgeRepo.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                brightness: Brightness.dark,
                seedColor: const Color(0xFF4C8DFF),
              ),
              home: ScreenStreamScreen(
                repository: mainScreenRepo,
                bridgeRepository: bridgeRepo,
                desktopRepository: desktopRepo,
                peerRepositoryFactory: (_) => peerScreenRepo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Mở chế độ Không chiếm chuột ngay cả khi đang ở máy chính và chưa bật RemoteDesktop
        await _tapScrollable(
          tester,
          find.byKey(const Key('screen-hybrid-toggle-chip')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('desktop-hybrid-panel')), findsOneWidget);
        expect(desktopRepo.fetchedAppsAddresses, contains('localhost:8787'));

        // Chuyển sang máy Bridge -> DesktopHybridPanel tự nạp dữ liệu theo URL của Bridge
        await tester.tap(find.byKey(const Key('screen-switch-bridge')));
        await tester.pumpAndSettle();

        expect(
          desktopRepo.fetchedAppsAddresses,
          contains('http://192.168.31.149:8787'),
        );
      },
    );
  });
}
