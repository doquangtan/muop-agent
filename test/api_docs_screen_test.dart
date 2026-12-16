import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/api_docs/data/openapi_repository.dart';
import 'package:muop_agent/features/api_docs/domain/openapi_exporter.dart';
import 'package:muop_agent/features/api_docs/domain/openapi_models.dart';
import 'package:muop_agent/features/api_docs/presentation/api_docs_screen.dart';

Map<String, dynamic> _sampleOpenApiJson() => {
  'openapi': '3.0.3',
  'info': {
    'title': 'Mướp Agent Server API',
    'version': '1.0.0',
    'description': 'Test spec',
  },
  'servers': [
    {'url': 'http://127.0.0.1:8787', 'description': 'Localhost'},
  ],
  'tags': [
    {'name': 'Chat & Scheduling', 'description': 'Gửi và dừng chat'},
    {'name': 'Meta & Health', 'description': 'Kiểm tra sống'},
  ],
  'paths': {
    '/api/chat/send': {
      'post': {
        'tags': ['Chat & Scheduling'],
        'operationId': 'chatSend',
        'summary': 'Gửi prompt tới AI Agent',
        'description': 'Khởi chạy lượt chat mới.',
        'requestBody': {
          'required': true,
          'content': {
            'application/json': {
              'schema': {'\$ref': '#/components/schemas/ChatSendRequest'},
              'example': {'prompt': 'Xin chào', 'projectPath': '/app'},
            },
          },
        },
        'responses': {
          '200': {
            'description': 'Thành công',
            'content': {
              'application/json': {
                'schema': {'\$ref': '#/components/schemas/ChatSendResponse'},
              },
            },
          },
        },
      },
    },
    '/api/ping': {
      'get': {
        'tags': ['Meta & Health'],
        'operationId': 'apiPing',
        'summary': 'Kiểm tra máy chủ',
        'description': 'Trả về status ok.',
        'parameters': [
          {
            'name': 'verbose',
            'in': 'query',
            'required': false,
            'description': 'Chi tiết',
            'schema': {'type': 'boolean'},
          },
        ],
        'responses': {
          '200': {
            'description': 'Thành công',
            'content': {
              'application/json': {
                'schema': {'\$ref': '#/components/schemas/OkResponse'},
              },
            },
          },
        },
      },
    },
  },
  'components': {
    'schemas': {
      'ChatSendRequest': {
        'type': 'object',
        'required': ['prompt'],
        'properties': {
          'prompt': {'type': 'string'},
          'projectPath': {'type': 'string'},
        },
      },
      'ChatSendResponse': {
        'type': 'object',
        'properties': {
          'ok': {'type': 'boolean'},
          'conversationId': {'type': 'string'},
        },
      },
      'OkResponse': {
        'type': 'object',
        'properties': {
          'ok': {'type': 'boolean'},
        },
      },
    },
  },
  'x-socketio-events': {
    'clientToServer': [
      {'event': 'chat:send', 'payload': 'ChatSendRequest', 'ack': 'ChatSendResponse'},
    ],
    'serverToClient': [
      {'event': 'chat:stream', 'payload': 'ChatTurnStreamState', 'when': 'Trong lượt chat'},
    ],
  },
};

void main() {
  group('OpenApiExporter', () {
    test('subset spec includes only referenced schemas and rewrites server url', () {
      final doc = OpenApiDocument.fromJson(_sampleOpenApiJson());
      final sendOp = doc.operations.firstWhere((o) => o.path == '/api/chat/send');

      final subset = OpenApiExporter.buildSubsetSpec(
        doc,
        selectedOps: [sendOp],
        baseUrl: 'http://192.168.1.99:8787',
      );

      expect((subset['paths'] as Map).keys, ['/api/chat/send']);
      expect(
        ((subset['servers'] as List).first as Map)['url'],
        'http://192.168.1.99:8787',
      );
      final schemas =
          ((subset['components'] as Map)['schemas'] as Map).keys.toSet();
      expect(schemas, {'ChatSendRequest', 'ChatSendResponse'});
      expect(schemas.contains('OkResponse'), isFalse);

      final yaml = OpenApiExporter.toYaml(subset);
      expect(yaml, contains('openapi: 3.0.3'));
      expect(yaml, contains('/api/chat/send:'));
      expect(yaml, contains('http://192.168.1.99:8787'));
    });

    test('toModelPromptMarkdown and toCurl produce model-ready text', () {
      final doc = OpenApiDocument.fromJson(_sampleOpenApiJson());
      final sendOp = doc.operations.firstWhere((o) => o.path == '/api/chat/send');

      final prompt = OpenApiExporter.toModelPromptMarkdown(
        doc,
        [sendOp],
        baseUrl: 'http://10.0.0.5:8787',
      );
      expect(prompt, contains('http://10.0.0.5:8787'));
      expect(prompt, contains('POST /api/chat/send'));
      expect(prompt, contains('"prompt": "Xin chào"'));
      expect(prompt, contains('curl -sS -X POST'));
    });
  });

  group('ApiDocsScreenView', () {
    late List<String> copiedTexts;

    setUp(() {
      copiedTexts = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedTexts.add(args['text']?.toString() ?? '');
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    testWidgets('loads OpenAPI spec, filters, expands, copies for model and tries endpoint', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1100, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final mockClient = MockClient((req) async {
        if (req.url.path == '/api/openapi.json') {
          return http.Response.bytes(
            utf8.encode(jsonEncode(_sampleOpenApiJson())),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/ping') {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'status': 'ok', 'port': 8787})),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('Not found', 404);
      });

      final repo = OpenApiRepository(client: mockClient);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: ApiDocsScreenView(
            serverAddress: '127.0.0.1:8787',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Mướp Agent Server API'), findsOneWidget);
      expect(find.text('OAS 3.0.3'), findsOneWidget);
      expect(find.text('/api/chat/send'), findsOneWidget);
      expect(find.text('/api/ping'), findsOneWidget);

      // Copy Prompt Model toàn bộ
      await tester.tap(find.byKey(const Key('api-copy-prompt-btn')));
      await tester.pumpAndSettle();
      expect(copiedTexts, isNotEmpty);
      expect(copiedTexts.last, contains('POST /api/chat/send'));
      expect(copiedTexts.last, contains('GET /api/ping'));

      // Tìm kiếm lọc còn /api/ping
      await tester.enterText(find.byKey(const Key('api-search-field')), 'ping');
      await tester.pumpAndSettle();
      expect(find.text('/api/ping'), findsOneWidget);
      expect(find.text('/api/chat/send'), findsNothing);

      // Mở rộng /api/ping và Thử gọi API
      await tester.tap(find.text('/api/ping'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Thử gọi API'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Thực thi'));
      await tester.pumpAndSettle();

      await tester.drag(find.byType(ListView), const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(find.text('HTTP 200'), findsOneWidget);
      expect(find.textContaining('"status": "ok"'), findsOneWidget);

      // Chuyển sang tab Schemas & Socket.IO
      await tester.tap(find.textContaining('Schemas'));
      await tester.pumpAndSettle();
      expect(find.text('ChatSendRequest'), findsOneWidget);

      await tester.tap(find.textContaining('Socket.IO'));
      await tester.pumpAndSettle();
      expect(find.text('chat:stream'), findsOneWidget);
    });

    testWidgets('shows Vietnamese error state when server is unreachable', (
      tester,
    ) async {
      final mockClient = MockClient((_) async => http.Response('error', 500));
      final repo = OpenApiRepository(client: mockClient);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: ApiDocsScreenView(
            serverAddress: '127.0.0.1:8787',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Không tải được tài liệu OpenAPI'), findsOneWidget);
      expect(find.text('Thử lại'), findsOneWidget);
    });

    testWidgets('uses built-in OpenAPI fallback when server returns 404', (
      tester,
    ) async {
      final mockClient = MockClient((_) async => http.Response('Not Found', 404));
      final repo = OpenApiRepository(client: mockClient);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: ApiDocsScreenView(
            serverAddress: '127.0.0.1:8787',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Mướp Agent Server API'), findsOneWidget);
      expect(find.textContaining('OpenAPI tích hợp sẵn'), findsOneWidget);
      expect(find.text('/api/ping'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('api-search-field')), 'ssh/exec');
      await tester.pumpAndSettle();
      expect(find.text('/api/ssh/exec'), findsOneWidget);
    });
  });
}
