import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/telegram/data/telegram_repository_impl.dart';
import 'package:muop_agent/features/telegram/domain/telegram_entities.dart';
import 'package:muop_agent/features/telegram/domain/telegram_repository.dart';
import 'package:muop_agent/features/telegram/presentation/telegram_settings_section.dart';

/// Repository giả: ghi lại lời gọi, trả trạng thái định sẵn, và có thể treo một lời gọi để kiểm tra trạng thái bận
class _FakeTelegramRepository implements TelegramBotRepository {
  _FakeTelegramRepository({required this.state});

  TelegramBotState state;
  Completer<TelegramBotState>? allowGate;
  String? allowError;

  /// Thông tin bot mà `getMe` trả về; `botError` làm lần làm mới thất bại; `botGate` treo lần làm mới
  TelegramBotInfo? botInfo = const TelegramBotInfo(
    id: '7',
    firstName: 'Muop Bot',
    username: 'muop_bot',
  );
  String? botError;
  Completer<void>? botGate;

  /// Nếu đặt, lưu cấu hình sẽ thất bại với thông báo này (không đổi trạng thái)
  String? saveError;
  final calls = <String>[];

  static TelegramBotState withUsers({
    bool hasToken = false,
    String url = '',
    TelegramBotInfo? bot,
    String registeredUrl = '',
    TelegramVerification? verification,
    List<TelegramUser>? users,
  }) => TelegramBotState(
    ok: true,
    error: '',
    hasToken: hasToken,
    tokenHint: hasToken ? '…WXYZ' : '',
    bot: bot,
    url: url,
    model: '',
    secret: 'Secret_abcdefgh-1234567890',
    webhookEndpoint: url.isEmpty ? '' : '$url/api/telegram/webhook',
    registeredUrl: registeredUrl,
    verification: verification,
    workspaceRoot: '/projects',
    users:
        users ??
        const [
          TelegramUser(
            userId: '42',
            username: 'ted',
            displayName: 'Ted',
            allowed: false,
            messageCount: 3,
            lastSeen: '2026-12-19T10:00:00Z',
          ),
          TelegramUser(
            userId: '77',
            username: '',
            displayName: 'Ann',
            allowed: true,
            messageCount: 1,
            lastSeen: '2026-12-19T09:00:00Z',
          ),
        ],
  );

  @override
  Future<TelegramBotState> fetchState(String address) async {
    calls.add('state');
    return state;
  }

  @override
  Future<TelegramBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  }) async {
    calls.add('config:${token.isEmpty ? '-' : token}|$url|$model');
    final failure = saveError;
    if (failure != null) {
      return TelegramBotState.failure(failure);
    }
    state = withUsers(
      hasToken: state.hasToken || token.isNotEmpty,
      url: url,
      users: state.users,
      bot: state.bot,
    );
    return state;
  }

  @override
  Future<TelegramBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  }) async {
    calls.add('webhook:$url|$secret');
    state = withUsers(
      hasToken: state.hasToken,
      url: url,
      bot: const TelegramBotInfo(id: '7', firstName: 'Muop Bot', username: 'muop_bot'),
      registeredUrl: '$url/api/telegram/webhook',
      users: state.users,
    );
    return state;
  }

  @override
  Future<TelegramBotState> refreshBot(String address) async {
    calls.add('bot');
    final gate = botGate;
    if (gate != null) await gate.future;
    final failure = botError;
    if (failure != null) {
      // Lỗi không đổi trạng thái đã biết: chỉ trả về để màn hình hiện thông báo
      return _withBot(state, state.bot, error: failure, ok: false);
    }
    state = _withBot(state, botInfo);
    return state;
  }

  @override
  Future<TelegramBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  }) async {
    calls.add('allow:$userId|$allowed');
    final gate = allowGate;
    if (gate != null) {
      await gate.future;
    }
    final error = allowError;
    if (error != null) {
      return TelegramBotState.failure(error);
    }
    state = withUsers(
      hasToken: state.hasToken,
      url: state.url,
      bot: state.bot,
      users: state.users
          .map(
            (u) => u.userId == userId
                ? TelegramUser(
                    userId: u.userId,
                    username: u.username,
                    displayName: u.displayName,
                    allowed: allowed,
                    messageCount: u.messageCount,
                    lastSeen: u.lastSeen,
                  )
                : u,
          )
          .toList(),
    );
    return state;
  }
}

/// Bản sao trạng thái với thông tin bot (và lỗi nếu có) khác
TelegramBotState _withBot(
  TelegramBotState s,
  TelegramBotInfo? bot, {
  String error = '',
  bool ok = true,
}) => TelegramBotState(
  ok: ok,
  error: error,
  hasToken: s.hasToken,
  tokenHint: s.tokenHint,
  bot: bot,
  url: s.url,
  model: s.model,
  secret: s.secret,
  webhookEndpoint: s.webhookEndpoint,
  registeredUrl: s.registeredUrl,
  verification: s.verification,
  workspaceRoot: s.workspaceRoot,
  users: s.users,
);

/// Danh sách model giả của server (như `GET /api/meta`)
ServerMeta _fakeMeta() => const ServerMeta(
  projects: [],
  availableModels: ['claude-cli:claude-sonnet-5-5-low', 'agy:gemini-4-argon-low'],
  modelLabels: {'agy:gemini-4-argon-low': 'Gemini 4 Argon (Low)'},
  modelContextLimits: {},
  hostname: 'test',
  lanIps: [],
  port: 8787,
  effortLevels: ['low', 'medium', 'high'],
);

Future<void> _pump(WidgetTester tester, _FakeTelegramRepository repo) async {
  tester.view.physicalSize = const Size(900, 2000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: TelegramBotSettingsSection(
          serverAddress: '192.168.1.10:8787',
          repository: repo,
          metaLoader: (_) async => _fakeMeta(),
          updates: Stream<dynamic>.empty(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Switch _allowSwitch(WidgetTester tester, String userId) => tester.widget<Switch>(
  find.byKey(ValueKey('telegram-allow-$userId')),
);

/// Nút thật nằm trong `BotBusyButton` (khóa là của widget bao ngoài)
FilledButton _button(WidgetTester tester, String key) => tester.widget<FilledButton>(
  find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(FilledButton),
  ),
);

void main() {
  testWidgets('hiện tên bot từ getMe đã lưu, không gọi lại khi đã có', (tester) async {
    final repo = _FakeTelegramRepository(
      state: _withBot(
        _FakeTelegramRepository.withUsers(hasToken: true),
        const TelegramBotInfo(id: '7', firstName: 'Muop Bot', username: 'muop_bot'),
      ),
    );
    await _pump(tester, repo);

    expect(find.text('Muop Bot'), findsOneWidget);
    expect(find.text('@muop_bot · ID 7'), findsOneWidget);
    expect(repo.calls, isNot(contains('bot')));
  });

  testWidgets('có token nhưng chưa có thông tin bot thì tự lấy khi mở màn hình', (tester) async {
    final repo = _FakeTelegramRepository(
      state: _FakeTelegramRepository.withUsers(hasToken: true),
    );
    await _pump(tester, repo);

    expect(repo.calls, contains('bot'));
    expect(find.text('Muop Bot'), findsOneWidget);
  });

  testWidgets('làm mới bot lỗi thì hiện thông báo và giữ thông tin cũ', (tester) async {
    final repo = _FakeTelegramRepository(
      state: _withBot(
        _FakeTelegramRepository.withUsers(hasToken: true),
        const TelegramBotInfo(id: '7', firstName: 'Muop Bot', username: 'muop_bot'),
      ),
    );
    await _pump(tester, repo);
    repo.botError = 'Telegram từ chối BOT_TOKEN: Unauthorized';

    await tester.tap(find.byKey(const ValueKey('telegram-refresh-bot')));
    await tester.pumpAndSettle();

    expect(find.text('Telegram từ chối BOT_TOKEN: Unauthorized'), findsOneWidget);
    expect(find.text('Muop Bot'), findsOneWidget);
  });

  testWidgets('đang lấy thông tin bot: hiện trạng thái bận, bấm lần hai không gọi thêm', (tester) async {
    final repo = _FakeTelegramRepository(
      state: _withBot(
        _FakeTelegramRepository.withUsers(hasToken: true),
        const TelegramBotInfo(id: '7', firstName: 'Muop Bot', username: 'muop_bot'),
      ),
    );
    await _pump(tester, repo);
    repo.botGate = Completer<void>();

    await tester.tap(find.byKey(const ValueKey('telegram-refresh-bot')));
    await tester.pump();
    // Nút cũ còn trong AnimatedSwitcher lúc chuyển: bấm lần nữa không được gọi thêm lượt
    await tester.tap(find.byKey(const ValueKey('telegram-refresh-bot')), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đang lấy thông tin bot…'), findsOneWidget);
    expect(repo.calls.where((c) => c == 'bot').length, 1);

    repo.botGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Đang lấy thông tin bot…'), findsNothing);
    expect(find.text('Muop Bot'), findsOneWidget);
  });

  testWidgets('lists users and bật/tắt quyền rồi đối soát với server', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers());
    await _pump(tester, repo);

    expect(find.text('Ted'), findsOneWidget);
    expect(find.text('Ann'), findsOneWidget);
    expect(_allowSwitch(tester, '42').value, isFalse);
    expect(_allowSwitch(tester, '77').value, isTrue);

    await tester.tap(find.byKey(const ValueKey('telegram-allow-42')));
    await tester.pumpAndSettle();

    expect(repo.calls, contains('allow:42|true'));
    expect(_allowSwitch(tester, '42').value, isTrue);
  });

  testWidgets('đang đổi quyền: hiện spinner tại dòng đó, công tắc khác bị khóa', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers())
      ..allowGate = Completer<TelegramBotState>();
    await _pump(tester, repo);

    await tester.tap(find.byKey(const ValueKey('telegram-allow-42')));
    await tester.pump();

    // Ngay khi bấm: dòng đang đổi có spinner, công tắc của dòng khác bị khóa
    expect(find.byKey(const ValueKey('spinner')), findsOneWidget);
    expect(tester.widget<Switch>(find.byKey(const ValueKey('telegram-allow-77'))).onChanged, isNull);
    // Dữ liệu chưa đổi cho tới khi server trả lời
    expect(_allowSwitch(tester, '42').value, isFalse);

    repo.allowGate!.complete(repo.state);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('spinner')), findsNothing);
  });

  testWidgets('server từ chối: báo lỗi và công tắc giữ nguyên trạng thái thật', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers())
      ..allowError = 'Người dùng này chưa nhắn tin với bot';
    await _pump(tester, repo);

    await tester.tap(find.byKey(const ValueKey('telegram-allow-42')));
    await tester.pumpAndSettle();

    expect(find.text('Người dùng này chưa nhắn tin với bot'), findsWidgets);
    expect(_allowSwitch(tester, '42').value, isFalse);
  });

  testWidgets('nút Set webhook chỉ bật khi có token, URL https và secret hợp lệ', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers());
    await _pump(tester, repo);

    expect(_button(tester, 'telegram-set-webhook').onPressed, isNull);

    await tester.enterText(find.widgetWithText(TextField, 'BOT_TOKEN'), '123456:ABCDEFGH');
    await tester.enterText(find.widgetWithText(TextField, 'URL công khai (https)'), 'https://bot.example.com');
    await tester.pump();
    expect(_button(tester, 'telegram-set-webhook').onPressed, isNotNull);

    // Secret có ký tự không hợp lệ theo Telegram (dấu cách): không cho đặt
    await tester.enterText(
      find.widgetWithText(TextField, 'Webhook token (secret_token)'),
      'bad secret',
    );
    await tester.pump();
    expect(_button(tester, 'telegram-set-webhook').onPressed, isNull);
  });

  testWidgets('đặt webhook xong: bot hiện ở khối đầu, webhook không còn dòng @bot', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers());
    await _pump(tester, repo);

    await tester.enterText(find.widgetWithText(TextField, 'BOT_TOKEN'), '123456:ABCDEFGH');
    await tester.enterText(find.widgetWithText(TextField, 'URL công khai (https)'), 'https://bot.example.com');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('telegram-set-webhook')));
    await tester.pumpAndSettle();

    expect(repo.calls.any((c) => c.startsWith('webhook:https://bot.example.com|')), isTrue);
    expect(find.text('Bot: @muop_bot'), findsNothing);
    expect(find.text('Muop Bot'), findsOneWidget);
    expect(find.text('Đang đăng ký: https://bot.example.com/api/telegram/webhook'), findsOneWidget);
  });

  testWidgets('chưa có người dùng: hiện hướng dẫn', (tester) async {
    final repo = _FakeTelegramRepository(
      state: _FakeTelegramRepository.withUsers(users: const []),
    );
    await _pump(tester, repo);

    expect(find.textContaining('Chưa có người dùng nào'), findsOneWidget);
  });

  test('parse trạng thái và người dùng từ JSON của server', () {
    final state = TelegramBotState.fromJson({
      'ok': true,
      'error': '',
      'hasToken': true,
      'tokenHint': '…WXYZ',
      'bot': {'id': '7', 'firstName': 'Muop Bot', 'username': 'muop_bot'},
      'url': 'https://bot.example.com',
      'model': 'agy:gemini-4-argon-low',
      'secret': 'abc',
      'webhookEndpoint': 'https://bot.example.com/api/telegram/webhook',
      'registeredUrl': 'https://bot.example.com/api/telegram/webhook',
      'verification': {'ok': false, 'outcome': 'error', 'hint': '403 Forbidden'},
      'workspaceRoot': '/projects',
      'users': [
        {
          'userId': '42',
          'username': 'ted',
          'displayName': '',
          'allowed': true,
          'messageCount': 5,
          'lastSeen': '2026-12-19T10:00:00Z',
        },
      ],
    });
    expect(state.bot?.username, 'muop_bot');
    expect(state.bot?.label, 'Muop Bot');
    expect(state.verification?.ok, isFalse);
    expect(state.verification?.hint, '403 Forbidden');
    expect(state.users.single.allowed, isTrue);
    // Không có tên hiển thị thì dùng @username
    expect(state.users.single.label, '@ted');
  });

  testWidgets('lưu lỗi: báo lỗi, KHÔNG báo đã lưu, và giữ nguyên token/URL đang nhập', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers())
      ..saveError = 'Máy chủ chưa có API Telegram (HTTP 404).';
    await _pump(tester, repo);

    await tester.enterText(find.widgetWithText(TextField, 'BOT_TOKEN'), '123456:ABCDEFGH');
    await tester.enterText(find.widgetWithText(TextField, 'URL công khai (https)'), 'https://bot.example.com');
    await tester.tap(find.byKey(const ValueKey('telegram-save-config')));
    await tester.pumpAndSettle();

    expect(find.text('Máy chủ chưa có API Telegram (HTTP 404).'), findsOneWidget);
    expect(find.text('Đã lưu cấu hình.'), findsNothing);
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, 'BOT_TOKEN')).controller!.text,
      '123456:ABCDEFGH',
    );
  });

  testWidgets('chuyển tab rồi quay lại: token/URL đang nhập còn nguyên', (tester) async {
    final repo = _FakeTelegramRepository(state: _FakeTelegramRepository.withUsers());
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        home: DefaultTabController(
          length: 3,
          child: Scaffold(
            body: TabBarView(
              children: [
                TelegramBotSettingsSection(
                  serverAddress: '192.168.1.10:8787',
                  repository: repo,
                  metaLoader: (_) async => _fakeMeta(),
                  updates: Stream<dynamic>.empty(),
                ),
                const Center(child: Text('tab khác')),
                const Center(child: Text('tab xa')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextField, 'BOT_TOKEN'), '123456:ABCDEFGH');
    await tester.enterText(find.widgetWithText(TextField, 'URL công khai (https)'), 'https://bot.example.com');
    await tester.pump();

    final tabs = DefaultTabController.of(tester.element(find.byType(TabBarView)));
    // Tab 2 không liền kề tab 0. Nếu state của tab 0 bị hủy, lúc quay lại initState sẽ tải lại trạng thái
    // (fetchState gọi thêm). Giữ sống thì không tải lại và ô nhập còn nguyên.
    final fetchesBefore = repo.calls.where((c) => c == 'state').length;
    tabs.animateTo(2);
    await tester.pumpAndSettle();
    expect(find.text('tab xa'), findsOneWidget);
    tabs.animateTo(0);
    await tester.pumpAndSettle();
    expect(repo.calls.where((c) => c == 'state').length, fetchesBefore);

    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, 'BOT_TOKEN')).controller!.text,
      '123456:ABCDEFGH',
    );
    expect(
      tester.widget<TextField>(find.widgetWithText(TextField, 'URL công khai (https)')).controller!.text,
      'https://bot.example.com',
    );
  });

  test('phản hồi máy chủ: 404 và ok:false không lý do đều là lỗi', () {
    final notFound = telegramStateFromReply(404, <String, dynamic>{});
    expect(notFound.ok, isFalse);
    expect(notFound.error, contains('HTTP 404'));

    final silent = telegramStateFromReply(200, <String, dynamic>{'ok': false, 'error': ''});
    expect(silent.ok, isFalse);
    expect(silent.error, isNotEmpty);

    final server = telegramStateFromReply(500, <String, dynamic>{'error': 'Lỗi DB'});
    expect(server.error, 'Lỗi DB');

    final ok = telegramStateFromReply(200, <String, dynamic>{'ok': true, 'error': ''});
    expect(ok.ok, isTrue);
    expect(ok.error, isEmpty);
  });

  test('secret và URL theo quy tắc của Telegram', () {
    final secret = generateTelegramSecret();
    expect(secret.length, 40);
    expect(isValidTelegramSecret(secret), isTrue);
    expect(isValidTelegramSecret(''), isFalse);
    expect(isValidTelegramSecret('a+b'), isFalse);
    expect(isValidTelegramSecret('a' * 257), isFalse);
    expect(isValidTelegramUrl(' https://x.example.com/ '), isTrue);
    expect(isValidTelegramUrl('http://x.example.com'), isFalse);
    expect(isValidTelegramUrl('https://'), isFalse);
  });
}
