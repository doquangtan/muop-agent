import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_entities.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/zalobot/presentation/zalobot_settings_section.dart';

/// Repository giả: ghi lại lời gọi, trả trạng thái định sẵn, và có thể treo một lời gọi để kiểm tra trạng thái bận
class _FakeZaloRepository implements ZaloBotRepository {
  _FakeZaloRepository({this.state = _emptyState});

  ZaloBotState state;
  Completer<ZaloBotState>? webhookGate;
  Completer<void>? allowGate;
  Completer<void>? botGate;

  /// Thông tin bot mà `getMe` trả về; `botError` làm lần làm mới thất bại
  ZaloBotInfo? botInfo = const ZaloBotInfo(
    id: '2251',
    displayName: 'Bot MuopAgents',
    accountName: 'bot.tniOEcCL',
  );
  String? botError;
  final calls = <String>[];

  static const _emptyState = ZaloBotState(
    ok: true,
    error: '',
    hasToken: false,
    tokenHint: '',
    url: '',
    model: '',
    secret: 'secret-abcdefgh-1234567890',
    webhookEndpoint: '',
    registeredUrl: '',
    verification: null,
    workspaceRoot: '/projects',
    users: [],
    groups: [],
  );

  static ZaloBotState withGroup({
    String registeredUrl = '',
    ZaloVerification? verification,
    bool hasToken = false,
  }) => ZaloBotState(
    ok: true,
    error: '',
    hasToken: hasToken,
    tokenHint: hasToken ? '…WXYZ' : '',
    url: 'https://bot.example.com',
    model: '',
    secret: 'secret-abcdefgh-1234567890',
    webhookEndpoint: 'https://bot.example.com/api/zalobot/webhook',
    registeredUrl: registeredUrl,
    verification: verification,
    workspaceRoot: '/projects',
    users: const [
      ZaloUser(
        userId: 'u-1',
        displayName: 'Ted',
        messageCount: 3,
        lastSeen: '2026-12-18T10:00:00Z',
        allowed: true,
      ),
      ZaloUser(
        userId: 'u-2',
        displayName: 'Ann',
        messageCount: 1,
        lastSeen: '2026-12-18T09:00:00Z',
        allowed: false,
      ),
    ],
    groups: [
      ZaloGroup(
        chatId: 'g-9',
        folderPath: '/projects/ZaloBot_g-9',
        conversationId: '',
      ),
    ],
  );

  @override
  Future<ZaloBotState> fetchState(String address) async {
    calls.add('state');
    return state;
  }

  @override
  Future<ZaloBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  }) async {
    calls.add('config:${token.isEmpty ? '-' : token}|$url|$model');
    state = ZaloBotState(
      ok: true,
      error: '',
      hasToken: state.hasToken || token.isNotEmpty,
      tokenHint: token.isEmpty ? state.tokenHint : '…WXYZ',
      url: url,
      model: model,
      secret: state.secret,
      webhookEndpoint: state.webhookEndpoint,
      registeredUrl: state.registeredUrl,
      verification: state.verification,
      workspaceRoot: state.workspaceRoot,
      users: state.users,
      groups: state.groups,
      bot: state.bot,
    );
    return state;
  }

  @override
  Future<ZaloBotState> refreshBot(String address) async {
    calls.add('bot');
    final gate = botGate;
    if (gate != null) await gate.future;
    final err = botError;
    if (err != null) {
      // Lỗi không đổi trạng thái đã biết: chỉ trả về để màn hình hiện thông báo
      return _withBot(state, state.bot, error: err, ok: false);
    }
    state = _withBot(state, botInfo);
    return state;
  }

  @override
  Future<ZaloBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  }) async {
    calls.add('webhook:$url|$secret');
    final gate = webhookGate;
    if (gate != null) {
      return gate.future;
    }
    return state;
  }

  @override
  Future<ZaloBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  }) async {
    calls.add('allow:$userId|$allowed');
    final gate = allowGate;
    if (gate != null) {
      await gate.future;
    }
    final users = state.users
        .map(
          (u) => u.userId == userId
              ? ZaloUser(
                  userId: u.userId,
                  displayName: u.displayName,
                  messageCount: u.messageCount,
                  lastSeen: u.lastSeen,
                  allowed: allowed,
                )
              : u,
        )
        .toList();
    state = ZaloBotState(
      ok: true,
      error: '',
      hasToken: state.hasToken,
      tokenHint: state.tokenHint,
      url: state.url,
      model: state.model,
      secret: state.secret,
      webhookEndpoint: state.webhookEndpoint,
      registeredUrl: state.registeredUrl,
      verification: state.verification,
      workspaceRoot: state.workspaceRoot,
      users: users,
      groups: state.groups,
      bot: state.bot,
    );
    return state;
  }
}

/// Bản sao trạng thái với thông tin bot (và lỗi nếu có) khác
ZaloBotState _withBot(
  ZaloBotState s,
  ZaloBotInfo? bot, {
  String error = '',
  bool ok = true,
}) => ZaloBotState(
  ok: ok,
  error: error,
  hasToken: s.hasToken,
  tokenHint: s.tokenHint,
  url: s.url,
  model: s.model,
  secret: s.secret,
  webhookEndpoint: s.webhookEndpoint,
  registeredUrl: s.registeredUrl,
  verification: s.verification,
  workspaceRoot: s.workspaceRoot,
  users: s.users,
  groups: s.groups,
  bot: bot,
);

/// Danh sách model giả của server (như `GET /api/meta`)
ServerMeta _fakeMeta() => const ServerMeta(
  projects: [],
  availableModels: [
    'claude-cli:claude-sonnet-5-5-low',
    'claude-cli:claude-sonnet-5-5-high',
    'agy:gemini-4-argon-low',
  ],
  modelLabels: {'agy:gemini-4-argon-low': 'Gemini 4 Argon (Low)'},
  modelContextLimits: {},
  hostname: 'test',
  lanIps: [],
  port: 8787,
  effortLevels: ['low', 'medium', 'high'],
);

Future<void> _pump(
  WidgetTester tester,
  _FakeZaloRepository repo, {
  ServerMeta? meta,
  Stream<dynamic>? updates,
}) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ZaloBotSettingsSection(
          serverAddress: '192.168.1.10:8787',
          repository: repo,
          metaLoader: (_) async => meta ?? _fakeMeta(),
          updates: updates,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

FilledButton _button(WidgetTester tester, String key) =>
    tester.widget<FilledButton>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(FilledButton),
      ),
    );

void main() {
  testWidgets('hiện tên bot từ getMe đã lưu, không gọi lại khi đã có', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _withBot(
        _FakeZaloRepository.withGroup(hasToken: true),
        const ZaloBotInfo(
          id: '2251',
          displayName: 'Bot MuopAgents',
          accountName: 'bot.tniOEcCL',
        ),
      ),
    );
    await _pump(tester, repo);

    expect(find.text('Bot MuopAgents'), findsOneWidget);
    expect(find.text('Tài khoản bot.tniOEcCL · ID 2251'), findsOneWidget);
    expect(repo.calls, isNot(contains('bot')));
  });

  testWidgets('có token nhưng chưa có thông tin bot thì tự lấy khi mở màn hình', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _FakeZaloRepository.withGroup(hasToken: true),
    );
    await _pump(tester, repo);

    expect(repo.calls, contains('bot'));
    expect(find.text('Bot MuopAgents'), findsOneWidget);
    expect(find.byKey(const ValueKey('zalobot-bot-missing')), findsNothing);
  });

  testWidgets('làm mới bot lỗi thì hiện thông báo và giữ thông tin cũ', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _withBot(
        _FakeZaloRepository.withGroup(hasToken: true),
        const ZaloBotInfo(
          id: '2251',
          displayName: 'Bot MuopAgents',
          accountName: 'bot.tniOEcCL',
        ),
      ),
    );
    await _pump(tester, repo);
    repo.botError = 'Zalo từ chối BOT_TOKEN: invalid token';

    await tester.tap(find.byKey(const ValueKey('zalobot-refresh-bot')));
    await tester.pumpAndSettle();

    expect(find.text('Zalo từ chối BOT_TOKEN: invalid token'), findsOneWidget);
    expect(find.text('Bot MuopAgents'), findsOneWidget);
  });

  testWidgets('đang lấy thông tin bot thì khóa nút làm mới và hiện trạng thái bận', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _withBot(
        _FakeZaloRepository.withGroup(hasToken: true),
        const ZaloBotInfo(
          id: '2251',
          displayName: 'Bot MuopAgents',
          accountName: 'bot.tniOEcCL',
        ),
      ),
    );
    await _pump(tester, repo);
    repo.botGate = Completer<void>();

    await tester.tap(find.byKey(const ValueKey('zalobot-refresh-bot')));
    await tester.pump();
    // Nút cũ còn nằm trong AnimatedSwitcher lúc chuyển: bấm lần nữa không được gọi thêm lượt
    await tester.tap(
      find.byKey(const ValueKey('zalobot-refresh-bot')),
      warnIfMissed: false,
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.calls.where((c) => c == 'bot').length, 1);
    expect(find.text('Đang lấy thông tin bot…'), findsOneWidget);
    expect(find.byKey(const ValueKey('zalobot-refresh-bot')), findsNothing);

    repo.botGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đang lấy thông tin bot…'), findsNothing);
    expect(find.text('Bot MuopAgents'), findsOneWidget);
  });

  test('generated secret has the expected length and charset', () {
    final s = generateZaloSecret();
    expect(s.length, 40);
    expect(RegExp(r'^[A-Za-z0-9]+$').hasMatch(s), isTrue);
    expect(isValidZaloSecret(s), isTrue);
    expect(isValidZaloUrl('http://a.example'), isFalse);
    expect(isValidZaloUrl('https://a.example'), isTrue);
  });

  testWidgets('Set webhook stays disabled until token and https URL are set', (
    tester,
  ) async {
    final repo = _FakeZaloRepository();
    await _pump(tester, repo);

    // Chưa có token, chưa có URL: khóa
    expect(_button(tester, 'zalobot-set-webhook').onPressed, isNull);

    // Có URL nhưng chưa có token: vẫn khóa
    await tester.enterText(
      find.byType(TextField).at(1),
      'https://bot.example.com',
    );
    await tester.pump();
    expect(_button(tester, 'zalobot-set-webhook').onPressed, isNull);

    // Có cả token và URL https: mở
    await tester.enterText(find.byType(TextField).at(0), '123456:ABCDEFGHIJ');
    await tester.pump();
    expect(_button(tester, 'zalobot-set-webhook').onPressed, isNotNull);

    // URL http bị khóa lại
    await tester.enterText(
      find.byType(TextField).at(1),
      'http://bot.example.com',
    );
    await tester.pump();
    expect(_button(tester, 'zalobot-set-webhook').onPressed, isNull);
  });

  testWidgets(
    'Set webhook shows busy label at once, saves token first, then reconciles',
    (tester) async {
      final repo = _FakeZaloRepository();
      await _pump(tester, repo);
      await tester.enterText(find.byType(TextField).at(0), '123456:ABCDEFGHIJ');
      await tester.enterText(
        find.byType(TextField).at(1),
        'https://bot.example.com',
      );
      await tester.pump();

      repo.webhookGate = Completer<ZaloBotState>();
      await tester.tap(find.byKey(const ValueKey('zalobot-set-webhook')));
      await tester.pump();

      // Trạng thái bận hiện ngay và nút bị khóa khi server chưa trả lời
      expect(find.text('Đang đặt webhook…'), findsOneWidget);
      expect(_button(tester, 'zalobot-set-webhook').onPressed, isNull);

      repo.webhookGate!.complete(
        _FakeZaloRepository.withGroup(
          hasToken: true,
          registeredUrl: 'https://bot.example.com/api/zalobot/webhook',
          verification: const ZaloVerification(
            ok: true,
            outcome: 'webhook.ok',
            hint: 'Your endpoint responded successfully.',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(repo.calls.first, startsWith('state'));
      expect(
        repo.calls.where((c) => c.startsWith('config:')).length,
        1,
        reason: 'token vừa nhập được lưu trước khi gọi setWebhook',
      );
      expect(
        repo.calls.any(
          (c) =>
              c.startsWith('webhook:https://bot.example.com/|') ||
              c.startsWith('webhook:https://bot.example.com|'),
        ),
        isTrue,
      );
      expect(
        find.text(
          'Đã đặt webhook: https://bot.example.com/api/zalobot/webhook',
        ),
        findsOneWidget,
      );
      expect(find.text('Đang đặt webhook…'), findsNothing);
    },
  );

  testWidgets('a failed setWebhook shows the error and unlocks the button', (
    tester,
  ) async {
    final repo = _FakeZaloRepository();
    await _pump(tester, repo);
    await tester.enterText(find.byType(TextField).at(0), '123456:ABCDEFGHIJ');
    await tester.enterText(
      find.byType(TextField).at(1),
      'https://bot.example.com',
    );
    await tester.pump();

    repo.webhookGate = Completer<ZaloBotState>();
    await tester.tap(find.byKey(const ValueKey('zalobot-set-webhook')));
    await tester.pump();
    repo.webhookGate!.complete(
      const ZaloBotState(
        ok: false,
        error: 'Zalo từ chối setWebhook: Unauthorized',
        hasToken: false,
        tokenHint: '',
        url: '',
        model: '',
        secret: '',
        webhookEndpoint: '',
        registeredUrl: '',
        verification: null,
        workspaceRoot: '',
        users: [],
        groups: [],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Zalo từ chối setWebhook: Unauthorized'), findsOneWidget);
    expect(find.text('Đang đặt webhook…'), findsNothing);
  });

  testWidgets('công tắc Cho phép bật/tắt quyền của người dùng và đối soát với server', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _FakeZaloRepository.withGroup(hasToken: true),
    );
    await _pump(tester, repo);

    expect(find.text('Ted'), findsOneWidget);
    expect(find.text('Ann'), findsOneWidget);
    expect(tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-1'))).value, isTrue);
    expect(tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-2'))).value, isFalse);

    await tester.tap(find.byKey(const ValueKey('zalo-allow-u-2')));
    await tester.pumpAndSettle();
    expect(repo.calls, contains('allow:u-2|true'));
    expect(tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-2'))).value, isTrue);

    await tester.tap(find.byKey(const ValueKey('zalo-allow-u-2')));
    await tester.pumpAndSettle();
    expect(repo.calls, contains('allow:u-2|false'));
    expect(tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-2'))).value, isFalse);
  });

  testWidgets(
    'đang đổi quyền: dòng đó hiện spinner, các công tắc khác bị khóa cho tới khi server trả lời',
    (tester) async {
      final repo = _FakeZaloRepository(
        state: _FakeZaloRepository.withGroup(hasToken: true),
      )..allowGate = Completer<void>();
      await _pump(tester, repo);

      await tester.tap(find.byKey(const ValueKey('zalo-allow-u-2')));
      await tester.pump();
      expect(find.byKey(const ValueKey('spinner')), findsOneWidget);
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-1'))).onChanged,
        isNull,
      );
      // Dữ liệu chưa đổi cho tới khi server trả lời
      expect(tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-2'))).value, isFalse);

      repo.allowGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('spinner')), findsNothing);
      expect(
        tester.widget<Switch>(find.byKey(const ValueKey('zalo-allow-u-1'))).onChanged,
        isNotNull,
      );
    },
  );

  testWidgets('model là ô chọn từ danh sách server, không phải ô nhập chữ', (
    tester,
  ) async {
    final repo = _FakeZaloRepository(
      state: _FakeZaloRepository.withGroup(hasToken: true),
    );
    await _pump(tester, repo);

    // Không còn ô nhập model: chỉ có ô chọn nhóm model
    expect(find.byKey(const ValueKey('zalobot-model')), findsOneWidget);
    expect(find.byType(DropdownButtonFormField<String>), findsWidgets);
    expect(find.text('Gemini 4 Argon'), findsNothing);

    // Mở ô chọn nhóm và chọn Gemini: mức được giữ/chọn mặc định, rồi lưu đúng id
    await tester.tap(find.byKey(const ValueKey('zalobot-model')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini 4 Argon').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('zalobot-save-config')));
    await tester.pumpAndSettle();
    expect(
      repo.calls.any(
        (c) => c.startsWith('config:') && c.endsWith('|agy:gemini-4-argon-low'),
      ),
      isTrue,
    );
  });

  testWidgets(
    'nhóm mới từ webhook (zalobot:update) hiện ngay, không cần mở lại màn',
    (tester) async {
      final repo = _FakeZaloRepository();
      final updates = StreamController<dynamic>.broadcast();
      addTearDown(updates.close);
      await _pump(tester, repo, updates: updates.stream);
      expect(find.text('Ted'), findsNothing);

      // Server đã ghi nhóm (webhook nhận tin nhóm), rồi phát sự kiện
      repo.state = _FakeZaloRepository.withGroup(hasToken: true);
      updates.add(<String, dynamic>{});
      await tester.pumpAndSettle();

      expect(find.text('Ted'), findsOneWidget);
    },
  );
}
