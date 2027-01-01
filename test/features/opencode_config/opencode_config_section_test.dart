import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/opencode_config/data/opencode_config_repository_impl.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_entities.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_repository.dart';
import 'package:muop_agent/features/opencode_config/presentation/opencode_config_section.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';

const _serverAddr = 'http://127.0.0.1:8787';
const _configPath = '/home/user/.config/opencode/opencode.json';
const _maskedKey = 'sk-1...abcd';

OpencodeStatus _installedStatus({bool configExists = true}) => OpencodeStatus(
  installed: true,
  binaryPath: '/usr/local/bin/opencode',
  version: 'v2.7.0',
  serverRunning: true,
  configPath: _configPath,
  configExists: configExists,
);

OpencodeStatus _notInstalledStatus() => const OpencodeStatus(
  installed: false,
  binaryPath: '',
  version: '',
  serverRunning: false,
  configPath: _configPath,
  configExists: false,
);

OpencodeConfigData _sampleConfig() => const OpencodeConfigData(
  path: _configPath,
  exists: true,
  raw: '{\n  "model": "my-openai/gpt-4o"\n}',
  config: {
    r'$schema': 'https://opencode.ai/config.json',
    'model': 'my-openai/gpt-4o',
    'small_model': 'my-openai/gpt-4o-mini',
    'provider': {
      'my-openai': {
        'npm': '@ai-sdk/openai-compatible',
        'name': 'My OpenAI',
        'options': {
          'baseURL': 'https://api.example.com/v1',
          // Mô phỏng server trả sẵn giá trị đã che trong config map
          'apiKey': _maskedKey,
        },
        'models': {
          'gpt-4o': {
            'name': 'GPT-4o',
            'limit': {'context': 128000, 'output': 16384},
          },
          'gpt-4o-mini': {
            'name': 'GPT-4o Mini',
            'limit': {'context': 128000, 'output': 8192},
          },
        },
      },
    },
  },
  providers: [
    OpencodeProviderConfig(
      id: 'my-openai',
      name: 'My OpenAI',
      npm: '@ai-sdk/openai-compatible',
      baseUrl: 'https://api.example.com/v1',
      hasApiKey: true,
      apiKeyMasked: _maskedKey,
      models: [
        OpencodeProviderModel(
          id: 'gpt-4o',
          name: 'GPT-4o',
          contextLimit: 128000,
          outputLimit: 16384,
        ),
        OpencodeProviderModel(
          id: 'gpt-4o-mini',
          name: 'GPT-4o Mini',
          contextLimit: 128000,
          outputLimit: 8192,
        ),
      ],
    ),
  ],
  model: 'my-openai/gpt-4o',
  smallModel: 'my-openai/gpt-4o-mini',
);

List<OpencodeModelEntry> _sampleModels() => const [
  OpencodeModelEntry(
    id: 'my-openai/gpt-4o',
    providerId: 'my-openai',
    modelId: 'gpt-4o',
    name: 'GPT-4o',
    provider: 'My OpenAI',
  ),
  OpencodeModelEntry(
    id: 'my-openai/gpt-4o-mini',
    providerId: 'my-openai',
    modelId: 'gpt-4o-mini',
    name: 'GPT-4o Mini',
    provider: 'My OpenAI',
  ),
];

class _FakeOpencodeConfigRepository implements OpencodeConfigRepository {
  _FakeOpencodeConfigRepository({
    OpencodeResult<OpencodeStatus>? statusResult,
    OpencodeResult<OpencodeConfigData>? configResult,
    OpencodeResult<List<OpencodeModelEntry>>? modelsResult,
  }) : statusResult =
           statusResult ?? OpencodeResult.success(_installedStatus()),
       configResult = configResult ?? OpencodeResult.success(_sampleConfig()),
       modelsResult = modelsResult ?? OpencodeResult.success(_sampleModels());

  OpencodeResult<OpencodeStatus> statusResult;
  OpencodeResult<OpencodeConfigData> configResult;
  OpencodeResult<List<OpencodeModelEntry>> modelsResult;

  Completer<OpencodeResult<OpencodeStatus>>? statusGate;
  Completer<OpencodeResult<OpencodeConfigData>>? saveGate;

  OpencodeResult<OpencodeConfigData>? saveResult;
  OpencodeResult<OpencodeConfigData>? saveRawResult;
  OpencodeResult<OpencodeValidationResult> validateResult =
      const OpencodeResult.success(OpencodeValidationResult(ok: true));

  final calls = <String>[];
  Map<String, dynamic>? lastSavedConfig;
  String? lastSavedRaw;
  int validateCallCount = 0;

  final _updates = StreamController<void>.broadcast();

  void emitConfigUpdate() => _updates.add(null);

  Future<void> dispose() => _updates.close();

  @override
  Stream<void> get configUpdates => _updates.stream;

  @override
  Future<OpencodeResult<OpencodeStatus>> fetchStatus(
    String serverAddress,
  ) async {
    calls.add('fetchStatus');
    final gate = statusGate;
    if (gate != null) return gate.future;
    return statusResult;
  }

  @override
  Future<OpencodeResult<OpencodeConfigData>> fetchConfig(
    String serverAddress,
  ) async {
    calls.add('fetchConfig');
    return configResult;
  }

  @override
  Future<OpencodeResult<List<OpencodeModelEntry>>> fetchModels(
    String serverAddress,
  ) async {
    calls.add('fetchModels');
    return modelsResult;
  }

  @override
  Future<OpencodeResult<OpencodeConfigData>> saveConfig(
    String serverAddress,
    Map<String, dynamic> config,
  ) async {
    calls.add('saveConfig');
    lastSavedConfig = config;
    final gate = saveGate;
    if (gate != null) return gate.future;
    final res = saveResult ?? configResult;
    if (res.ok && res.data != null) {
      configResult = res;
    }
    return res;
  }

  @override
  Future<OpencodeResult<OpencodeConfigData>> saveRawConfig(
    String serverAddress,
    String raw,
  ) async {
    calls.add('saveRawConfig');
    lastSavedRaw = raw;
    final gate = saveGate;
    if (gate != null) return gate.future;
    final res = saveRawResult ?? configResult;
    if (res.ok && res.data != null) {
      configResult = res;
    }
    return res;
  }

  @override
  Future<OpencodeResult<OpencodeValidationResult>> validateConfig(
    String serverAddress, {
    Map<String, dynamic>? config,
    String? raw,
  }) async {
    calls.add('validateConfig');
    validateCallCount++;
    return validateResult;
  }
}

class _FakeSocketTransport implements SocketTransport {
  final _controllers = <String, StreamController<dynamic>>{};

  void emitEvent(String event, [dynamic data]) {
    _controllers[event]?.add(data);
  }

  @override
  String get connectedBaseUrl => _serverAddr;

  @override
  bool get connected => true;

  @override
  Stream<bool> get statusStream => const Stream.empty();

  @override
  Stream<void> get connectEvents => const Stream.empty();

  @override
  Stream<dynamic> on(String event) =>
      (_controllers[event] ??= StreamController<dynamic>.broadcast()).stream;

  @override
  void emit(String event, [dynamic data]) {}

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) async => null;

  Future<void> dispose() async {
    for (final c in _controllers.values) {
      await c.close();
    }
  }
}

Future<void> _pumpSection(
  WidgetTester tester,
  OpencodeConfigRepository repo, {
  Size size = const Size(1000, 820),
  bool disableAnimations = false,
  Duration validateDebounce = const Duration(milliseconds: 200),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(disableAnimations: disableAnimations),
        child: child!,
      ),
      home: Scaffold(
        body: OpencodeConfigSection(
          serverAddress: _serverAddr,
          repository: repo,
          validateDebounce: validateDebounce,
        ),
      ),
    ),
  );
}

Future<void> _advance(WidgetTester tester, [int ms = 300]) async {
  await tester.pump();
  await tester.pump(Duration(milliseconds: ms));
  await tester.pump(Duration(milliseconds: ms));
}

void main() {
  group('OpencodeConfigSection — trạng thái và luồng chính', () {
    testWidgets('trạng thái đang tải hiện ThrottledSpinner và chữ tiếng Việt', (
      tester,
    ) async {
      final gate = Completer<OpencodeResult<OpencodeStatus>>();
      final repo = _FakeOpencodeConfigRepository()..statusGate = gate;
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo);
      await tester.pump();

      expect(find.byKey(const ValueKey('opencode-loading')), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsOneWidget);
      expect(find.text('Đang tải cấu hình opencode…'), findsOneWidget);

      gate.complete(OpencodeResult.success(_installedStatus()));
      await _advance(tester);

      expect(find.byKey(const ValueKey('opencode-loading')), findsNothing);
      expect(find.text('Đã cài đặt opencode'), findsOneWidget);
      expect(find.text('v2.7.0'), findsOneWidget);
      expect(find.text('Tệp cấu hình: $_configPath'), findsOneWidget);
    });

    testWidgets('trạng thái chưa cài và cấu hình rỗng hiện rõ chữ tiếng Việt', (
      tester,
    ) async {
      final repo = _FakeOpencodeConfigRepository(
        statusResult: OpencodeResult.success(_notInstalledStatus()),
        configResult: const OpencodeResult.success(
          OpencodeConfigData(path: _configPath, exists: false),
        ),
        modelsResult: const OpencodeResult.success([]),
      );
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo);
      await _advance(tester);

      expect(find.text('Không tìm thấy opencode'), findsOneWidget);
      expect(find.text('Chưa có tệp'), findsOneWidget);
      expect(
        find.byKey(const Key('opencode-empty-config-banner')),
        findsOneWidget,
      );
      expect(find.text('Chưa có provider nào trong cấu hình.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('trạng thái lỗi tải ban đầu và bấm Thử lại khôi phục được', (
      tester,
    ) async {
      final repo = _FakeOpencodeConfigRepository(
        statusResult: const OpencodeResult.failure(
          'Không kết nối được máy chủ opencode.',
        ),
        configResult: const OpencodeResult.failure(
          'Không kết nối được máy chủ opencode.',
        ),
      );
      addTearDown(repo.dispose);

      await _pumpSection(tester, repo);
      await _advance(tester);

      expect(find.byKey(const ValueKey('opencode-load-error')), findsOneWidget);
      expect(find.text('Không kết nối được máy chủ opencode.'), findsOneWidget);

      // Máy chủ hồi phục và bấm Thử lại
      repo.statusResult = OpencodeResult.success(_installedStatus());
      repo.configResult = OpencodeResult.success(_sampleConfig());

      await tester.tap(find.byKey(const Key('opencode-retry-button')));
      await _advance(tester);

      expect(find.byKey(const ValueKey('opencode-load-error')), findsNothing);
      expect(find.text('Đã cài đặt opencode'), findsOneWidget);
    });

    testWidgets(
      'lưu biểu mẫu: hiện "Đang lưu…" + khóa nút ngay, sau khi server xác nhận gọi GET đối soát',
      (tester) async {
        final saveGate = Completer<OpencodeResult<OpencodeConfigData>>();
        final repo = _FakeOpencodeConfigRepository()..saveGate = saveGate;
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);
        repo.calls.clear();

        final saveBtnFinder = find.byKey(
          const Key('opencode-save-form-button'),
        );
        await tester.ensureVisible(saveBtnFinder);
        await tester.tap(saveBtnFinder);
        await tester.pump();

        // Trong vòng 1 khung hình: nhãn đổi thành "Đang lưu…" và nút bị khóa
        expect(find.text('Đang lưu…'), findsOneWidget);
        expect(find.byType(ThrottledSpinner), findsOneWidget);
        final busyBtn = tester.widget<ButtonStyleButton>(saveBtnFinder);
        expect(busyBtn.onPressed, isNull);

        // Server xác nhận lưu thành công
        saveGate.complete(OpencodeResult.success(_sampleConfig()));
        await _advance(tester);

        expect(find.text('Đang lưu…'), findsNothing);
        expect(find.text('Lưu'), findsOneWidget);
        expect(find.text('Đã lưu cấu hình opencode.'), findsOneWidget);
        // Đối soát GET sau thao tác lưu
        expect(
          repo.calls,
          containsAllInOrder(['saveConfig', 'fetchStatus', 'fetchConfig']),
        );
      },
    );

    testWidgets(
      'lưu thất bại: tắt trạng thái bận, hiện lỗi tiếng Việt và vẫn đối soát GET',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository()
          ..saveResult = const OpencodeResult.failure(
            'Không ghi được tệp opencode.json (thiếu quyền ghi).',
          );
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);
        repo.calls.clear();

        final saveBtnFinder = find.byKey(
          const Key('opencode-save-form-button'),
        );
        await tester.ensureVisible(saveBtnFinder);
        await tester.tap(saveBtnFinder);
        await _advance(tester);

        expect(find.text('Đang lưu…'), findsNothing);
        final btnAfter = tester.widget<ButtonStyleButton>(saveBtnFinder);
        expect(btnAfter.onPressed, isNotNull);
        expect(
          find.text('Không ghi được tệp opencode.json (thiếu quyền ghi).'),
          findsOneWidget,
        );
        expect(
          repo.calls,
          containsAllInOrder(['saveConfig', 'fetchStatus', 'fetchConfig']),
        );
      },
    );
  });

  group('OpencodeConfigSection — bảo mật API key che & quản lý provider', () {
    testWidgets(
      'apiKey che luôn hiển thị che và KHÔNG bị gửi lại thành khóa mới khi sửa provider',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository();
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);

        // Thẻ provider hiển thị giá trị đã che
        expect(find.text('API key: $_maskedKey'), findsOneWidget);

        // Mở hộp thoại Sửa provider đầu tiên
        await tester.tap(find.byKey(const Key('opencode-provider-edit-0')));
        await _advance(tester);

        // Ô API key mặc định ẩn và KHÔNG được điền sẵn chuỗi đã che
        final apiKeyField = tester.widget<TextField>(
          find.byKey(const Key('opencode-provider-apikey-field')),
        );
        expect(apiKeyField.obscureText, isTrue);
        expect(apiKeyField.controller?.text, isEmpty);

        // Sửa tên provider mà không đụng API key
        await tester.enterText(
          find.byKey(const Key('opencode-provider-name-field')),
          'My OpenAI Updated',
        );
        await tester.tap(
          find.byKey(const Key('opencode-provider-save-dialog')),
        );
        await _advance(tester);

        // Bấm Lưu lên server
        final saveBtn = find.byKey(const Key('opencode-save-form-button'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await _advance(tester);

        final saved = repo.lastSavedConfig;
        expect(saved, isNotNull);
        final providerMap =
            (saved!['provider'] as Map<String, dynamic>)['my-openai']
                as Map<String, dynamic>;
        expect(providerMap['name'], 'My OpenAI Updated');
        final options = providerMap['options'] as Map<String, dynamic>;
        expect(options['baseURL'], 'https://api.example.com/v1');
        // QUAN TRỌNG: apiKey đã che KHÔNG có mặt trong payload gửi đi
        expect(options.containsKey('apiKey'), isFalse);
      },
    );

    testWidgets(
      'nhập khóa mới rồi bấm "Giữ nguyên" hủy khóa mới; nhập khóa mới thật sẽ gửi đúng khóa mới',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository();
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);

        // 1) Nhập khóa rồi bấm "Giữ nguyên"
        await tester.tap(find.byKey(const Key('opencode-provider-edit-0')));
        await _advance(tester);

        await tester.enterText(
          find.byKey(const Key('opencode-provider-apikey-field')),
          'sk-temp-draft',
        );
        await tester.pump();

        // Nút hiện/ẩn hoạt động
        await tester.tap(
          find.byKey(const Key('opencode-provider-apikey-toggle')),
        );
        await tester.pump();
        expect(
          tester
              .widget<TextField>(
                find.byKey(const Key('opencode-provider-apikey-field')),
              )
              .obscureText,
          isFalse,
        );

        // Bấm "Giữ nguyên" -> xóa ô nhập và ẩn lại
        await tester.tap(
          find.byKey(const Key('opencode-provider-apikey-keep')),
        );
        await tester.pump();
        final afterKeep = tester.widget<TextField>(
          find.byKey(const Key('opencode-provider-apikey-field')),
        );
        expect(afterKeep.controller?.text, isEmpty);
        expect(afterKeep.obscureText, isTrue);

        // 2) Nhập khóa mới thật và lưu
        await tester.enterText(
          find.byKey(const Key('opencode-provider-apikey-field')),
          'sk-brand-new-999',
        );
        await tester.tap(
          find.byKey(const Key('opencode-provider-save-dialog')),
        );
        await _advance(tester);

        final saveBtn = find.byKey(const Key('opencode-save-form-button'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await _advance(tester);

        final options =
            ((repo.lastSavedConfig!['provider']
                        as Map<String, dynamic>)['my-openai']
                    as Map<String, dynamic>)['options']
                as Map<String, dynamic>;
        expect(options['apiKey'], 'sk-brand-new-999');
      },
    );

    testWidgets(
      'thêm provider mới mặc định npm @ai-sdk/openai-compatible cùng model context/output',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository(
          configResult: const OpencodeResult.success(
            OpencodeConfigData(path: _configPath, exists: false),
          ),
          modelsResult: const OpencodeResult.success([]),
        );
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);

        await tester.tap(find.byKey(const Key('opencode-add-provider-button')));
        await _advance(tester);

        // NPM mặc định phải là @ai-sdk/openai-compatible
        final npmField = tester.widget<TextField>(
          find.byKey(const Key('opencode-provider-npm-field')),
        );
        expect(npmField.controller?.text, kDefaultOpencodeNpm);

        await tester.enterText(
          find.byKey(const Key('opencode-provider-id-field')),
          'local-vllm',
        );
        await tester.enterText(
          find.byKey(const Key('opencode-provider-name-field')),
          'Local vLLM',
        );
        await tester.enterText(
          find.byKey(const Key('opencode-provider-baseurl-field')),
          'http://127.0.0.1:8000/v1',
        );

        await tester.tap(find.byKey(const Key('opencode-provider-add-model')));
        await tester.pump();

        await tester.enterText(
          find.byKey(const Key('opencode-model-id-0')),
          'qwen-2.5',
        );
        await tester.enterText(
          find.byKey(const Key('opencode-model-name-0')),
          'Qwen 2.5',
        );
        await tester.enterText(
          find.byKey(const Key('opencode-model-context-0')),
          '65536',
        );
        await tester.enterText(
          find.byKey(const Key('opencode-model-output-0')),
          '8192',
        );

        await tester.tap(
          find.byKey(const Key('opencode-provider-save-dialog')),
        );
        await _advance(tester);

        expect(find.text('Local vLLM'), findsOneWidget);

        final saveBtn = find.byKey(const Key('opencode-save-form-button'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await _advance(tester);

        final savedProvider =
            (repo.lastSavedConfig!['provider']
                    as Map<String, dynamic>)['local-vllm']
                as Map<String, dynamic>;
        expect(savedProvider['npm'], '@ai-sdk/openai-compatible');
        expect(
          (savedProvider['options'] as Map<String, dynamic>)['baseURL'],
          'http://127.0.0.1:8000/v1',
        );
        final model =
            (savedProvider['models'] as Map<String, dynamic>)['qwen-2.5']
                as Map<String, dynamic>;
        expect(model['name'], 'Qwen 2.5');
        expect(model['limit'], {'context': 65536, 'output': 8192});
      },
    );
  });

  group('OpencodeConfigSection — tab JSON thô, socket và responsive', () {
    testWidgets(
      'tab JSON thô kiểm tra hợp lệ bằng debounce (không polling) và lưu được',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository()
          ..validateResult = const OpencodeResult.success(
            OpencodeValidationResult(
              ok: false,
              errors: ['Thiếu dấu ngoặc đóng ở dòng 2'],
            ),
          );
        addTearDown(repo.dispose);

        await _pumpSection(
          tester,
          repo,
          validateDebounce: const Duration(milliseconds: 150),
        );
        await _advance(tester);

        await tester.tap(find.byKey(const Key('opencode-tab-raw')));
        await _advance(tester);

        expect(
          find.byKey(const Key('opencode-raw-json-field')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const Key('opencode-raw-json-field')),
          '{"model": ',
        );
        await tester.pump();
        expect(find.text('Đang kiểm tra hợp lệ…'), findsOneWidget);
        expect(repo.validateCallCount, 0);

        // Hết thời gian debounce -> gọi /validate đúng 1 lần
        await tester.pump(const Duration(milliseconds: 200));
        expect(repo.validateCallCount, 1);
        expect(find.text('JSON không hợp lệ'), findsOneWidget);
        expect(find.text('• Thiếu dấu ngoặc đóng ở dòng 2'), findsOneWidget);

        // Chờ thêm lâu vẫn KHÔNG polling gọi lại /validate
        await tester.pump(const Duration(seconds: 5));
        expect(repo.validateCallCount, 1);

        // Sửa sang JSON hợp lệ
        repo.validateResult = const OpencodeResult.success(
          OpencodeValidationResult(ok: true),
        );
        await tester.enterText(
          find.byKey(const Key('opencode-raw-json-field')),
          '{"model": "my-openai/gpt-4o"}',
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(repo.validateCallCount, 2);
        expect(find.text('JSON hợp lệ'), findsOneWidget);

        // Lưu JSON thô
        final saveRawBtn = find.byKey(const Key('opencode-save-raw-button'));
        await tester.ensureVisible(saveRawBtn);
        await tester.tap(saveRawBtn);
        await _advance(tester);

        expect(repo.lastSavedRaw, '{"model": "my-openai/gpt-4o"}');
        expect(find.text('Đã lưu cấu hình opencode.'), findsOneWidget);
      },
    );

    testWidgets(
      'sự kiện socket opencode:config:update tự tải lại khi sạch và hiện banner khi đang sửa dở',
      (tester) async {
        final repo = _FakeOpencodeConfigRepository();
        addTearDown(repo.dispose);

        await _pumpSection(tester, repo);
        await _advance(tester);
        repo.calls.clear();

        // Khi chưa có thay đổi nháp -> tự đối soát ngay
        repo.emitConfigUpdate();
        await _advance(tester);
        expect(repo.calls, contains('fetchConfig'));

        // Đánh dấu có thay đổi nháp (xóa provider) rồi phát socket update
        repo.calls.clear();
        await tester.tap(find.byKey(const Key('opencode-provider-delete-0')));
        await tester.pump();
        expect(find.text('Có thay đổi chưa lưu'), findsOneWidget);

        repo.emitConfigUpdate();
        await _advance(tester);

        // Không ghi đè nháp, mà hiện banner cho phép bấm Tải lại
        expect(
          find.byKey(const Key('opencode-external-update-banner')),
          findsOneWidget,
        );
        expect(repo.calls, isNot(contains('fetchConfig')));

        await tester.tap(find.byKey(const Key('opencode-reload-external')));
        await _advance(tester);

        expect(repo.calls, contains('fetchConfig'));
        expect(find.text('My OpenAI'), findsOneWidget);
      },
    );

    testWidgets('giao diện mobile hẹp và bật reduce motion không lỗi bố cục', (
      tester,
    ) async {
      final repo = _FakeOpencodeConfigRepository();
      addTearDown(repo.dispose);

      await _pumpSection(
        tester,
        repo,
        size: const Size(390, 800),
        disableAnimations: true,
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('Đã cài đặt opencode'), findsOneWidget);
      expect(find.text('My OpenAI'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'SettingsScreen có mục opencode và mở được OpencodeConfigSection',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        container
            .read(serverAddressProvider.notifier)
            .change('192.168.1.50:8787');

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: buildAppTheme(
                seedColor: const Color(0xFF4C8DFF),
                brightness: Brightness.dark,
              ),
              home: const SettingsScreen(),
            ),
          ),
        );
        await tester.pump();

        final opencodeMenu = find.byKey(const Key('settings-menu-opencode'));
        expect(opencodeMenu, findsOneWidget);

        await tester.tap(opencodeMenu);
        await _advance(tester, 350);

        expect(
          find.byKey(const ValueKey('settings-page-opencode')),
          findsOneWidget,
        );
        expect(find.byType(OpencodeConfigSection), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('OpencodeConfigRepositoryImpl & buildOpencodeConfigPayload', () {
    test('buildOpencodeConfigPayload không gửi apiKey che và giữ khóa lạ', () {
      final payload = buildOpencodeConfigPayload(
        baseConfig: {
          r'$schema': 'https://opencode.ai/config.json',
          'mcp': {
            'demo': {'type': 'local'},
          },
          'provider': {
            'custom': {
              'npm': '@ai-sdk/openai-compatible',
              'options': {
                'baseURL': 'https://old.example/v1',
                'apiKey': 'sk-1...abcd',
                'timeout': 30000,
              },
            },
          },
        },
        model: 'custom/m1',
        smallModel: '',
        providers: const [
          OpencodeProviderDraft(
            id: 'custom',
            originalId: 'custom',
            name: 'Custom',
            npm: '@ai-sdk/openai-compatible',
            baseUrl: 'https://new.example/v1',
            hasApiKey: true,
            apiKeyMasked: 'sk-1...abcd',
            // Mô phỏng người dùng lỡ dán đúng chuỗi đã che
            newApiKey: 'sk-1...abcd',
            models: [
              OpencodeProviderModel(
                id: 'm1',
                name: 'Model 1',
                contextLimit: 32000,
                outputLimit: 4096,
              ),
            ],
          ),
        ],
      );

      expect(payload[r'$schema'], 'https://opencode.ai/config.json');
      expect(payload['mcp'], {
        'demo': {'type': 'local'},
      });
      expect(payload['model'], 'custom/m1');
      expect(payload.containsKey('small_model'), isFalse);

      final provider =
          (payload['provider'] as Map<String, dynamic>)['custom']
              as Map<String, dynamic>;
      final options = provider['options'] as Map<String, dynamic>;
      expect(options['baseURL'], 'https://new.example/v1');
      expect(options['timeout'], 30000);
      expect(options.containsKey('apiKey'), isFalse);
    });

    test(
      'OpencodeConfigRepositoryImpl gọi đúng endpoint và báo lỗi tiếng Việt',
      () async {
        final socket = _FakeSocketTransport();
        addTearDown(socket.dispose);

        final requests = <(String, String, Map<String, dynamic>?)>[];
        final repo = OpencodeConfigRepositoryImpl(
          socket,
          requester:
              (
                address,
                method,
                path, {
                body,
                timeout = const Duration(seconds: 15),
              }) async {
                requests.add((method, path, body));
                if (path == '/api/opencode/status') {
                  return (
                    200,
                    {
                      'installed': true,
                      'binaryPath': '/usr/bin/opencode',
                      'version': '2.7.0',
                      'serverRunning': false,
                      'configPath': _configPath,
                      'configExists': true,
                    },
                  );
                }
                if (path == '/api/opencode/models') {
                  return (
                    200,
                    {
                      'items': [
                        {
                          'id': 'p1/m1',
                          'providerId': 'p1',
                          'modelId': 'm1',
                          'name': 'M1',
                          'provider': 'P1',
                        },
                      ],
                    },
                  );
                }
                if (path == '/api/opencode/config/validate') {
                  return (400, {'error': 'Cú pháp JSON không hợp lệ'});
                }
                return (404, <String, dynamic>{});
              },
        );

        final st = await repo.fetchStatus(_serverAddr);
        expect(st.ok, isTrue);
        expect(st.data!.version, '2.7.0');

        final models = await repo.fetchModels(_serverAddr);
        expect(models.ok, isTrue);
        expect(models.data!.single.id, 'p1/m1');

        final invalid = await repo.validateConfig(_serverAddr, raw: '{');
        expect(invalid.ok, isFalse);
        expect(invalid.error, 'Cú pháp JSON không hợp lệ');

        final notFound = await repo.fetchConfig(_serverAddr);
        expect(notFound.ok, isFalse);
        expect(notFound.error, contains('404'));

        var notified = false;
        final sub = repo.configUpdates.listen((_) => notified = true);
        socket.emitEvent('opencode:config:update', {'ok': true});
        await Future<void>.delayed(Duration.zero);
        expect(notified, isTrue);
        await sub.cancel();

        expect(requests.map((r) => '${r.$1} ${r.$2}').toList(), [
          'GET /api/opencode/status',
          'GET /api/opencode/models',
          'POST /api/opencode/config/validate',
          'GET /api/opencode/config',
        ]);
      },
    );
  });
}
