import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/permission_request_card.dart';

/// Thẻ quyết định quyền dùng tool của Claude: bấm là khóa ngay, chỉ đổi khi máy chủ trả lời.
void main() {
  PermissionRequest request({
    String tool = 'Write',
    Map<String, dynamic> input = const {
      'file_path': '/tmp/p/perm.txt',
      'content': 'OK',
    },
  }) => PermissionRequest(
    requestId: 'perm-1',
    toolName: tool,
    input: input,
    createdAt: DateTime(2026, 12, 11, 12),
  );

  Future<void> pump(
    WidgetTester tester, {
    required PermissionRequest r,
    required Future<String?> Function(bool allow) onAnswer,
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
          body: Padding(
            padding: const EdgeInsets.all(10),
            child: PermissionRequestCard(request: r, onAnswer: onAnswer),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  test('ChatTurnStreamState đọc và ghi lại yêu cầu quyền', () {
    final json = {
      'conversationId': 'c1',
      'projectPath': '/tmp',
      'userPrompt': 'x',
      'streamingText': '',
      'isRunning': true,
      'activeStepType': 'tool_use',
      'startedAt': '2026-12-11T12:00:00Z',
      'permissionRequest': {
        'requestId': 'perm-7',
        'toolName': 'Bash',
        'input': {'command': 'ls -la', 'description': 'liệt kê'},
        'createdAt': '2026-12-11T12:00:01Z',
      },
    };
    final state = ChatTurnStreamState.fromJson(json);
    expect(state.permissionRequest, isNotNull);
    expect(state.permissionRequest!.requestId, 'perm-7');
    expect(state.permissionRequest!.summary, 'ls -la');
    expect(
      state.toJson()['permissionRequest'],
      containsPair('toolName', 'Bash'),
    );

    final cleared = ChatTurnStreamState.fromJson({...json})
        .copyWith(clearPermissionRequest: true);
    expect(cleared.permissionRequest, isNull);
    expect(
      ChatTurnStreamState.fromJson({...json}).toJson()['permissionRequest'],
      isNotNull,
    );
    expect(
      ChatTurnStreamState.fromJson({...json, 'permissionRequest': null})
          .permissionRequest,
      isNull,
    );
  });

  testWidgets('hiện tên tool, tóm tắt đầu vào và hai nút', (tester) async {
    await pump(tester, r: request(), onAnswer: (_) async => null);
    expect(find.text('Agent muốn dùng Write'), findsOneWidget);
    expect(find.text('/tmp/p/perm.txt'), findsOneWidget);
    expect(find.text('Cho phép'), findsOneWidget);
    expect(find.text('Từ chối'), findsOneWidget);
  });

  testWidgets('bấm Cho phép khóa nút ngay và giữ trạng thái khi máy chủ nhận', (
    tester,
  ) async {
    final completer = Completer<String?>();
    final calls = <bool>[];
    await pump(
      tester,
      r: request(),
      onAnswer: (allow) {
        calls.add(allow);
        return completer.future;
      },
    );

    await tester.tap(find.byKey(const Key('permission-request-allow')));
    await tester.pump();
    expect(calls, [true]);
    expect(find.text('Đang cho phép…'), findsOneWidget);
    final allow = tester.widget<FilledButton>(
      find.byKey(const Key('permission-request-allow')),
    );
    final deny = tester.widget<OutlinedButton>(
      find.byKey(const Key('permission-request-deny')),
    );
    expect(allow.onPressed, isNull);
    expect(deny.onPressed, isNull);

    // Máy chủ nhận: vẫn đang xử lý cho tới khi thẻ bị gỡ bởi trạng thái stream
    completer.complete(null);
    await tester.pump();
    expect(find.text('Đang cho phép…'), findsOneWidget);
    expect(find.byKey(const Key('permission-request-error')), findsNothing);
  });

  testWidgets('máy chủ từ chối thì hiện lỗi và mở lại nút', (tester) async {
    await pump(
      tester,
      r: request(),
      onAnswer: (allow) async => 'Yêu cầu quyền này không còn đang chờ',
    );
    await tester.tap(find.byKey(const Key('permission-request-deny')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Yêu cầu quyền này không còn đang chờ'), findsOneWidget);
    expect(find.text('Đang từ chối…'), findsNothing);
    final allow = tester.widget<FilledButton>(
      find.byKey(const Key('permission-request-allow')),
    );
    expect(allow.onPressed, isNotNull);
  });

  testWidgets('bấm Từ chối gửi allow=false', (tester) async {
    final calls = <bool>[];
    await pump(
      tester,
      r: request(tool: 'Bash', input: const {'command': 'rm -rf x'}),
      onAnswer: (allow) async {
        calls.add(allow);
        return null;
      },
    );
    expect(find.text('Agent muốn dùng Bash'), findsOneWidget);
    await tester.tap(find.byKey(const Key('permission-request-deny')));
    await tester.pump();
    expect(calls, [false]);
    expect(find.text('Đang từ chối…'), findsOneWidget);
  });
}
