import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/desktop/data/desktop_repository_impl.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';

class _FakeSocketGateway extends SocketGateway {
  final Map<String, StreamController<dynamic>> _controllers = {};

  @override
  Stream<dynamic> on(String event) {
    return _controllers
        .putIfAbsent(event, () => StreamController<dynamic>.broadcast())
        .stream;
  }

  void dispatch(String event, dynamic payload) {
    final ctrl = _controllers[event];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(payload);
    }
  }

  void closeAll() {
    for (final ctrl in _controllers.values) {
      if (!ctrl.isClosed) ctrl.close();
    }
    _controllers.clear();
  }
}

void main() {
  group('PointerPolicy', () {
    test('round-trip apiValue, fromApi mặc định allow (gồm giá trị cũ confirm) và nhãn tiếng Việt', () {
      for (final policy in PointerPolicy.values) {
        expect(PointerPolicy.fromApi(policy.apiValue), policy);
        expect(
          PointerPolicy.fromApi(' ${policy.apiValue.toUpperCase()} '),
          policy,
        );
        expect(policy.shortDescription, isNotEmpty);
      }

      expect(PointerPolicy.allow.apiValue, 'allow');
      expect(PointerPolicy.allow.label, 'Cho phép dùng chuột');
      expect(PointerPolicy.deny.apiValue, 'deny');
      expect(PointerPolicy.deny.label, 'Không cho dùng chuột');

      // Giá trị cũ "confirm" ánh xạ sang allow (không còn cơ chế hỏi).
      expect(PointerPolicy.fromApi('confirm'), PointerPolicy.allow);
      expect(PointerPolicy.fromApi(null), PointerPolicy.allow);
      expect(PointerPolicy.fromApi(''), PointerPolicy.allow);
      expect(PointerPolicy.fromApi('unknown'), PointerPolicy.allow);
    });
  });

  group('Desktop entities JSON parsing', () {
    test('DesktopStatus parse đầy đủ và lỗi nghiệp vụ', () {
      final status = DesktopStatus.fromJson({
        'ok': true,
        'supported': true,
        'session': 'wayland',
        'a11yEnabled': true,
        'capabilities': ['zenity', 'gio', 'atspi', 'mpris'],
        'pointerEventsLast10Min': 7,
        'pointerPolicy': 'deny',
        'hints': ['Kiểm tra bounds.space trên Wayland.'],
      });
      expect(status.ok, isTrue);
      expect(status.supported, isTrue);
      expect(status.session, 'wayland');
      expect(status.a11yEnabled, isTrue);
      expect(status.capabilities, ['zenity', 'gio', 'atspi', 'mpris']);
      expect(status.hasAtspi, isTrue);
      expect(status.hasMpris, isTrue);
      expect(status.pointerEventsLast10Min, 7);
      expect(status.pointerPolicy, PointerPolicy.deny);
      expect(status.hints, ['Kiểm tra bounds.space trên Wayland.']);
      expect(status.error, isEmpty);

      final failed = DesktopStatus.fromJson({
        'ok': false,
        'error': 'Điều khiển desktop chưa hỗ trợ trên hệ điều hành này',
      });
      expect(failed.ok, isFalse);
      expect(failed.supported, isFalse);
      expect(failed.pointerPolicy, PointerPolicy.allow);
      expect(
        failed.error,
        'Điều khiển desktop chưa hỗ trợ trên hệ điều hành này',
      );
    });

    test('DesktopApp, DesktopWindow, DesktopAppsResult parse ref/nodeRef', () {
      final appsResult = DesktopAppsResult.fromJson({
        'ok': true,
        'apps': [
          {
            'ref': 'app-1',
            'name': 'Firefox',
            'pid': 4242,
            'windows': [
              {'ref': 'win-1', 'title': 'Trang chủ', 'focused': true},
              {'ref': 'win-2', 'title': 'Cài đặt', 'focused': false},
            ],
          },
        ],
      });
      expect(appsResult.ok, isTrue);
      expect(appsResult.apps, hasLength(1));
      final app = appsResult.apps.first;
      expect(app.ref, 'app-1');
      expect(app.nodeRef, 'app-1');
      expect(app.name, 'Firefox');
      expect(app.pid, 4242);
      expect(app.windows, hasLength(2));
      expect(app.windows.first.ref, 'win-1');
      expect(app.windows.first.nodeRef, 'win-1');
      expect(app.windows.first.title, 'Trang chủ');
      expect(app.windows.first.focused, isTrue);

      final err = DesktopAppsResult.fromJson({
        'ok': false,
        'error': 'D-Bus không phản hồi trong 3 giây',
      });
      expect(err.ok, isFalse);
      expect(err.apps, isEmpty);
      expect(err.error, 'D-Bus không phản hồi trong 3 giây');
    });

    test('DesktopNode, DesktopBounds và DesktopTreeResult', () {
      final tree = DesktopTreeResult.fromJson({
        'ok': true,
        'truncated': true,
        'nodes': [
          {
            'ref': 'node-save',
            'role': 'push button',
            'name': 'Lưu',
            'description': 'Lưu tài liệu',
            'states': ['enabled', 'showing', 'focused'],
            'actions': ['click'],
            'text': 'Lưu',
            'value': 1.5,
            'bounds': {'x': -5, 'y': 10, 'w': 80, 'h': 32, 'space': 'window'},
            'depth': 2,
            'parentRef': 'toolbar-1',
            'childCount': 0,
          },
        ],
      });
      expect(tree.ok, isTrue);
      expect(tree.truncated, isTrue);
      expect(tree.nodes, hasLength(1));
      final node = tree.nodes.first;
      expect(node.ref, 'node-save');
      expect(node.nodeRef, 'node-save');
      expect(node.role, 'push button');
      expect(node.name, 'Lưu');
      expect(node.description, 'Lưu tài liệu');
      expect(node.states, ['enabled', 'showing', 'focused']);
      expect(node.actions, ['click']);
      expect(node.isFocused, isTrue);
      expect(node.isEditable, isFalse);
      expect(node.text, 'Lưu');
      expect(node.value, 1.5);
      expect(node.bounds, isNotNull);
      expect(node.bounds!.x, -5);
      expect(node.bounds!.y, 10);
      expect(node.bounds!.w, 80);
      expect(node.bounds!.h, 32);
      expect(node.bounds!.space, 'window');
      expect(node.depth, 2);
      expect(node.parentRef, 'toolbar-1');
      expect(node.childCount, 0);

      final err = DesktopTreeResult.fromJson({
        'ok': false,
        'error': 'Không tìm thấy ứng dụng hoặc cửa sổ phù hợp',
      });
      expect(err.ok, isFalse);
      expect(err.nodes, isEmpty);
      expect(err.error, 'Không tìm thấy ứng dụng hoặc cửa sổ phù hợp');
    });

    test('DesktopActResult, DesktopTextResult, DesktopMediaResult', () {
      final act = DesktopActResult.fromJson({
        'ok': true,
        'performed': true,
        'after': {
          'ref': 'chk-1',
          'role': 'check box',
          'name': 'Tự động lưu',
          'description': '',
          'states': ['checked', 'enabled'],
          'actions': ['click'],
          'depth': 0,
          'childCount': 0,
        },
      });
      expect(act.ok, isTrue);
      expect(act.performed, isTrue);
      expect(act.after?.ref, 'chk-1');
      expect(act.after?.states, contains('checked'));

      final textRes = DesktopTextResult.fromJson({
        'ok': true,
        'performed': true,
        'text': 'Xin chào',
        'truncated': true,
        'nextPosition': 20000,
      });
      expect(textRes.ok, isTrue);
      expect(textRes.performed, isTrue);
      expect(textRes.text, 'Xin chào');
      expect(textRes.truncated, isTrue);
      expect(textRes.nextPosition, 20000);

      final mediaList = DesktopMediaResult.fromJson({
        'ok': true,
        'players': ['spotify', 'vlc'],
      });
      expect(mediaList.ok, isTrue);
      expect(mediaList.players, ['spotify', 'vlc']);

      final mediaStatus = DesktopMediaResult.fromJson({
        'ok': true,
        'player': 'spotify',
        'status': 'Playing',
        'title': 'Lofi',
        'positionUs': 15000000,
      });
      expect(mediaStatus.ok, isTrue);
      expect(mediaStatus.player, 'spotify');
      expect(mediaStatus.status, 'Playing');
      expect(mediaStatus.title, 'Lofi');
      expect(mediaStatus.positionUs, 15000000);

      final mediaErr = DesktopMediaResult.fromJson({
        'ok': false,
        'error': 'Không có trình phát MPRIS nào đang chạy.',
      });
      expect(mediaErr.ok, isFalse);
      expect(mediaErr.error, 'Không có trình phát MPRIS nào đang chạy.');
    });

    test('DesktopPolicyEvent, DesktopActionOutcome, PointerAuth/Blocked', () {
      final evt = DesktopPolicyEvent.fromJson({
        'policy': 'allow',
        'pointerEventsLast10Min': 3,
      });
      expect(evt.policy, PointerPolicy.allow);
      expect(evt.pointerEventsLast10Min, 3);

      final outcome = DesktopActionOutcome.fromJson({
        'ok': true,
        'a11yEnabled': true,
        'pid': 999,
        'policy': 'deny',
      });
      expect(outcome.ok, isTrue);
      expect(outcome.a11yEnabled, isTrue);
      expect(outcome.pid, 999);
      expect(outcome.policy, PointerPolicy.deny);

      final auth = PointerAuthResult.fromJson({
        'ok': false,
        'policy': 'deny',
        'error': 'Chính sách hiện tại đang chặn chuột.',
      });
      expect(auth.ok, isFalse);
      expect(auth.policy, PointerPolicy.deny);
      expect(auth.error, 'Chính sách hiện tại đang chặn chuột.');

      final blocked = PointerBlockedEvent.fromJson({
        'policy': 'deny',
        'error': 'Chính sách đang chặn dùng chuột.',
      });
      expect(blocked.policy, PointerPolicy.deny);
      expect(blocked.error, 'Chính sách đang chặn dùng chuột.');
    });
  });

  group('DesktopRepositoryImpl HTTP & Socket', () {
    late HttpServer server;
    late String baseUrl;
    late _FakeSocketGateway gateway;
    late DesktopRepositoryImpl repo;
    final recorded =
        <({String method, String path, String query, Object? body})>[];

    setUp(() async {
      recorded.clear();
      gateway = _FakeSocketGateway();
      repo = DesktopRepositoryImpl(gateway);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';

      unawaited(() async {
        await for (final req in server) {
          final rawBody = await utf8.decoder.bind(req).join();
          final decoded = rawBody.isEmpty ? null : jsonDecode(rawBody);
          recorded.add((
            method: req.method,
            path: req.uri.path,
            query: req.uri.query,
            body: decoded,
          ));

          void sendJson(Map<String, dynamic> data, {int status = 200}) {
            req.response
              ..statusCode = status
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(data));
          }

          switch ('${req.method} ${req.uri.path}') {
            case 'GET /api/desktop/status':
              sendJson({
                'ok': true,
                'supported': true,
                'session': 'x11',
                'a11yEnabled': true,
                'capabilities': ['atspi', 'gio'],
                'pointerEventsLast10Min': 2,
                'pointerPolicy': 'allow',
                'hints': [],
              });
            case 'POST /api/desktop/a11y/enable':
              sendJson({'ok': true, 'a11yEnabled': true});
            case 'GET /api/desktop/apps':
              sendJson({
                'ok': true,
                'apps': [
                  {
                    'ref': 'a1',
                    'name': 'Files',
                    'pid': 100,
                    'windows': [
                      {'ref': 'w1', 'title': 'Home', 'focused': true},
                    ],
                  },
                ],
              });
            case 'POST /api/desktop/tree':
              sendJson({
                'ok': true,
                'truncated': false,
                'nodes': [
                  {
                    'ref': 'n1',
                    'role': 'button',
                    'name': 'Mở',
                    'description': '',
                    'states': ['enabled'],
                    'actions': ['click'],
                    'depth': 0,
                    'childCount': 0,
                  },
                ],
              });
            case 'POST /api/desktop/find':
              sendJson({
                'ok': true,
                'nodes': [
                  {
                    'ref': 'n2',
                    'role': 'entry',
                    'name': 'Tìm kiếm',
                    'description': '',
                    'states': ['editable'],
                    'actions': [],
                    'depth': 1,
                    'childCount': 0,
                  },
                ],
              });
            case 'POST /api/desktop/act':
              if (decoded is Map && decoded['ref'] == 'stale') {
                sendJson({
                  'ok': false,
                  'error': 'Phần tử không còn tồn tại, hãy desk_find lại',
                });
              } else {
                sendJson({'ok': true, 'performed': true, 'after': null});
              }
            case 'POST /api/desktop/text':
              sendJson({
                'ok': true,
                'performed': true,
                'text': 'abc',
                'truncated': false,
              });
            case 'POST /api/desktop/launch':
              sendJson({'ok': true, 'pid': 555});
            case 'POST /api/desktop/open':
              sendJson({'ok': true});
            case 'POST /api/desktop/media':
              sendJson({'ok': true, 'player': 'vlc', 'status': 'Paused'});
            case 'GET /api/desktop/policy':
              sendJson({'ok': true, 'policy': 'allow'});
            case 'POST /api/desktop/policy':
              if (decoded is Map && decoded['policy'] == 'deny') {
                sendJson({
                  'ok': false,
                  'error': 'Vai trò viewer không được phép điều khiển desktop.',
                }, status: HttpStatus.forbidden);
              } else {
                sendJson({'ok': true, 'policy': (decoded as Map)['policy']});
              }
            default:
              sendJson({'ok': false, 'error': 'Not found'}, status: 404);
          }
          await req.response.close();
        }
      }());
    });

    tearDown(() async {
      gateway.closeAll();
      await server.close(force: true);
    });

    test('gọi đúng toàn bộ endpoint REST của DesktopRepository', () async {
      final status = await repo.fetchStatus(baseUrl);
      expect(status.ok, isTrue);
      expect(status.session, 'x11');

      final a11y = await repo.enableA11y(baseUrl);
      expect(a11y.ok, isTrue);
      expect(a11y.a11yEnabled, isTrue);

      final apps = await repo.fetchApps(baseUrl, onlyWithWindows: false);
      expect(apps.ok, isTrue);
      expect(apps.apps.single.name, 'Files');
      expect(recorded.last.query, 'onlyWithWindows=false');

      final tree = await repo.fetchTree(
        baseUrl,
        ref: 'w1',
        app: 'Files',
        window: 'Home',
        maxDepth: 3,
        maxNodes: 50,
        interactiveOnly: true,
      );
      expect(tree.ok, isTrue);
      expect(tree.nodes.single.ref, 'n1');
      expect(recorded.last.body, {
        'ref': 'w1',
        'app': 'Files',
        'window': 'Home',
        'maxDepth': 3,
        'maxNodes': 50,
        'interactiveOnly': true,
      });

      final found = await repo.findNodes(
        baseUrl,
        app: 'Files',
        role: 'entry',
        nameContains: 'Tìm',
        limit: 10,
      );
      expect(found.ok, isTrue);
      expect(found.nodes.single.isEditable, isTrue);
      expect(recorded.last.body, {
        'app': 'Files',
        'role': 'entry',
        'nameContains': 'Tìm',
        'limit': 10,
      });

      final actOk = await repo.act(
        baseUrl,
        ref: 'n1',
        action: 'click',
        value: 1,
      );
      expect(actOk.ok, isTrue);
      expect(actOk.performed, isTrue);
      expect(recorded.last.body, {'ref': 'n1', 'action': 'click', 'value': 1});

      final actErr = await repo.act(baseUrl, ref: 'stale', action: 'click');
      expect(actErr.ok, isFalse);
      expect(actErr.error, contains('không còn tồn tại'));

      final textRes = await repo.textOp(
        baseUrl,
        ref: 'n2',
        op: 'set',
        text: 'abc',
        position: 0,
      );
      expect(textRes.ok, isTrue);
      expect(textRes.text, 'abc');
      expect(recorded.last.body, {
        'ref': 'n2',
        'op': 'set',
        'text': 'abc',
        'position': 0,
      });

      final launched = await repo.launchApp(
        baseUrl,
        app: 'org.gnome.Files',
        args: ['/tmp'],
      );
      expect(launched.ok, isTrue);
      expect(launched.pid, 555);
      expect(recorded.last.body, {
        'app': 'org.gnome.Files',
        'args': ['/tmp'],
      });

      final opened = await repo.openTarget(
        baseUrl,
        target: 'https://example.com',
      );
      expect(opened.ok, isTrue);
      expect(recorded.last.body, {'target': 'https://example.com'});

      final media = await repo.mediaOp(baseUrl, op: 'status', player: 'vlc');
      expect(media.ok, isTrue);
      expect(media.player, 'vlc');
      expect(media.status, 'Paused');
      expect(recorded.last.body, {'op': 'status', 'player': 'vlc'});

      final pol = await repo.fetchPolicy(baseUrl);
      expect(pol.ok, isTrue);
      expect(pol.policy, PointerPolicy.allow);

      final saved = await repo.savePolicy(baseUrl, PointerPolicy.allow);
      expect(saved.ok, isTrue);
      expect(saved.policy, PointerPolicy.allow);

      // Lỗi 403 viewer vẫn trả thông báo tiếng Việt của máy chủ
      final forbidden = await repo.savePolicy(baseUrl, PointerPolicy.deny);
      expect(forbidden.ok, isFalse);
      expect(
        forbidden.error,
        'Vai trò viewer không được phép điều khiển desktop.',
      );

      // Địa chỉ rỗng không gọi mạng
      final emptyAddr = await repo.fetchStatus('');
      expect(emptyAddr.ok, isFalse);
      expect(emptyAddr.error, isNotEmpty);
    });

    test('policyEvents lắng nghe desktop:policy từ SocketGateway', () async {
      final events = <DesktopPolicyEvent>[];
      final sub = repo.policyEvents.listen(events.add);
      addTearDown(sub.cancel);

      gateway.dispatch('desktop:policy', {
        'policy': 'allow',
        'pointerEventsLast10Min': 4,
      });
      gateway.dispatch('desktop:policy', [
        {'policy': 'deny', 'pointerEventsLast10Min': 0},
      ]);
      gateway.dispatch('desktop:policy', 'invalid');

      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(2));
      expect(events[0].policy, PointerPolicy.allow);
      expect(events[0].pointerEventsLast10Min, 4);
      expect(events[1].policy, PointerPolicy.deny);
      expect(events[1].pointerEventsLast10Min, 0);
    });
  });

  group('ScreenRepositoryImpl pointer authorization & blocked stream', () {
    test('authorizePointer gọi POST /api/screen/authorize-pointer', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final receivedReasons = <String?>[];

      unawaited(() async {
        await for (final req in server) {
          final raw = await utf8.decoder.bind(req).join();
          final body = raw.isEmpty
              ? const <String, dynamic>{}
              : Map<String, dynamic>.from(jsonDecode(raw) as Map);
          receivedReasons.add(body['reason']?.toString());

          if (req.uri.path == '/api/screen/authorize-pointer') {
            if (body['reason'] == 'deny-case') {
              req.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode({
                    'ok': false,
                    'policy': 'deny',
                    'error': 'Đang chặn chuột.',
                  }),
                );
            } else if (body['reason'] == 'viewer-case') {
              req.response
                ..statusCode = HttpStatus.forbidden
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode({
                    'ok': false,
                    'error':
                        'Vai trò viewer không được phép điều khiển desktop.',
                  }),
                );
            } else {
              req.response
                ..statusCode = HttpStatus.ok
                ..headers.contentType = ContentType.json
                ..write(jsonEncode({'ok': true, 'policy': 'allow'}));
            }
          }
          await req.response.close();
        }
      }());

      final gateway = _FakeSocketGateway();
      addTearDown(gateway.closeAll);
      final repo = ScreenRepositoryImpl(
        gateway,
        baseUrlOf: () => 'http://127.0.0.1:${server.port}',
      );

      final okRes = await repo.authorizePointer(reason: 'Bấm nút Lưu');
      expect(okRes.ok, isTrue);
      expect(okRes.policy, PointerPolicy.allow);
      expect(okRes.error, isEmpty);

      final denyRes = await repo.authorizePointer(reason: 'deny-case');
      expect(denyRes.ok, isFalse);
      expect(denyRes.policy, PointerPolicy.deny);
      expect(denyRes.error, 'Đang chặn chuột.');

      final viewerRes = await repo.authorizePointer(reason: 'viewer-case');
      expect(viewerRes.ok, isFalse);
      expect(
        viewerRes.error,
        'Vai trò viewer không được phép điều khiển desktop.',
      );

      expect(receivedReasons, ['Bấm nút Lưu', 'deny-case', 'viewer-case']);
    });

    test('inputBlockedStream nhận sự kiện screen:input-blocked', () async {
      final gateway = _FakeSocketGateway();
      addTearDown(gateway.closeAll);
      final repo = ScreenRepositoryImpl(gateway, baseUrlOf: () => '');

      final blockedEvents = <PointerBlockedEvent>[];
      final sub = repo.inputBlockedStream.listen(blockedEvents.add);
      addTearDown(sub.cancel);

      gateway.dispatch('screen:input-blocked', {
        'policy': 'deny',
        'error': 'Chính sách chặn chuột đang bật.',
      });
      gateway.dispatch('screen:input-blocked', [
        {'policy': 'deny', 'error': 'Chính sách chặn chuột.'},
      ]);

      await Future<void>.delayed(Duration.zero);
      expect(blockedEvents, hasLength(2));
      expect(blockedEvents[0].policy, PointerPolicy.deny);
      expect(blockedEvents[0].error, 'Chính sách chặn chuột đang bật.');
      expect(blockedEvents[1].policy, PointerPolicy.deny);
      expect(blockedEvents[1].error, 'Chính sách chặn chuột.');
    });
  });
}
