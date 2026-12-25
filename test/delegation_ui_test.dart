import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_settings_section.dart';
import 'package:muop_agent/features/delegation/presentation/pm_mode_chip.dart';

class _FakeDelegationRepo extends DelegationRepository {
  _FakeDelegationRepo({
    DelegationSettings? settings,
    PmModeStatus? pmStatus,
    List<String>? available,
  })  : available = available ??
            const [
              'claude-cli:claude-sonnet-5-5',
              'agy:gemini-2.5-pro',
            ],
        _settings = settings ?? const DelegationSettings(),
        _pmStatus = pmStatus ??
            const PmModeStatus(
              conversationId: 'c1',
              rootConversationId: 'c1',
              enabled: false,
              featureEnabled: true,
              configuredModelCount: 2,
              depth: 0,
              maxDepth: 2,
              usedSubagents: 1,
              maxSubagents: 6,
              remainingSubagents: 5,
              runningSubagents: 0,
              maxConcurrentTotal: 2,
            );

  DelegationSettings _settings;
  final List<String> available;
  PmModeStatus _pmStatus;
  DelegationSettings? savedSettings;

  @override
  Future<DelegationSettings?> fetchSettings(String address) async => _settings;

  @override
  Future<String?> saveSettings(
    String address,
    DelegationSettings settings,
  ) async {
    savedSettings = settings;
    _settings = settings;
    return null;
  }

  @override
  Future<List<String>> fetchAvailableModels(String address) async => available;

  @override
  Future<DelegationModelMeta> fetchModelMeta(String address) async =>
      DelegationModelMeta(
        models: available,
        labels: const {'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5 (High)'},
        effortLevels: const ['low', 'medium', 'high', 'xhigh', 'max'],
      );

  @override
  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async =>
      _pmStatus;

  @override
  Future<String?> setPmMode(
    String address, {
    required String conversationId,
    required bool enabled,
  }) async {
    _pmStatus = PmModeStatus(
      conversationId: _pmStatus.conversationId,
      rootConversationId: _pmStatus.rootConversationId,
      enabled: enabled,
      featureEnabled: _pmStatus.featureEnabled,
      configuredModelCount: _pmStatus.configuredModelCount,
      depth: _pmStatus.depth,
      maxDepth: _pmStatus.maxDepth,
      usedSubagents: _pmStatus.usedSubagents,
      maxSubagents: _pmStatus.maxSubagents,
      remainingSubagents: _pmStatus.remainingSubagents,
      runningSubagents: _pmStatus.runningSubagents,
      maxConcurrentTotal: _pmStatus.maxConcurrentTotal,
    );
    return null;
  }
}

void main() {
  testWidgets('DelegationSettingsSection hiển thị và lưu maxDepth / maxSubagents', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    final repo = _FakeDelegationRepo(
      settings: const DelegationSettings(
        enabled: true,
        maxDepth: 1,
        maxSubagents: 6,
        models: [
          DelegationModelRule(
            model: 'claude-cli:claude-sonnet-5-5',
            roleHint: 'backend',
          ),
          DelegationModelRule(
            model: 'agy:gemini-2.5-pro',
            roleHint: 'frontend',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: DelegationSettingsSection(
            serverAddress: 'localhost:8787',
            repository: repo,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Bảng hiện tên model và mức, không hiện id kỹ thuật
    expect(find.text('Claude Sonnet 5.5'), findsOneWidget);
    expect(find.text('claude-sonnet-5-5'), findsNothing);
    expect(find.text('Gemini 2.5 Pro'), findsOneWidget);
    expect(find.text('#1'), findsOneWidget);
    expect(find.text('#2'), findsOneWidget);

    await tester.drag(find.byType(ListView).first, const Offset(0, -800));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('delegation-save-button')));
    await tester.pumpAndSettle();

    expect(repo.savedSettings, isNotNull);
    expect(find.text('Đã lưu cấu hình điều phối model.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PmModeChip bật/tắt PM Mode và đối soát từ server', (tester) async {
    final repo = _FakeDelegationRepo();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: PmModeChip(
            serverAddress: 'localhost:8787',
            conversationId: 'c1',
            repository: repo,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('PM'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pm-mode-chip')));
    await tester.pumpAndSettle();

    expect(find.text('PM 1/6'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('sửa mức suy nghĩ sau khi thêm và chọn ưu tiên model theo độ khó Wave', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final repo = _FakeDelegationRepo(
      available: const [
        'claude-cli:claude-sonnet-5-5-medium',
        'claude-cli:claude-sonnet-5-5-high',
        'claude-cli:claude-sonnet-5-5-max',
        'claude-cli:claude-haiku-5-5-high',
      ],
      settings: const DelegationSettings(
        enabled: true,
        models: [
          DelegationModelRule(
            model: 'claude-cli:claude-sonnet-5-5-high',
            roleHint: 'backend',
            complexities: ['medium'],
          ),
          DelegationModelRule(
            model: 'claude-cli:claude-haiku-5-5-high',
            roleHint: 'frontend',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: DelegationSettingsSection(
            serverAddress: 'localhost:8787',
            repository: repo,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Không còn card Wave tách rời; chip Wave nằm ngay trong từng dòng bảng model
    expect(find.byKey(const Key('delegation-complexity-card')), findsNothing);
    expect(
      find.byKey(
        const ValueKey(
          'delegation-wave-claude-cli:claude-haiku-5-5-high-large',
        ),
      ),
      findsOneWidget,
    );

    // Đổi mức suy nghĩ trực tiếp trên dòng #1: High -> Max
    final effortBtn = find.byKey(
      const ValueKey('delegation-effort-claude-cli:claude-sonnet-5-5-high'),
    );
    await tester.ensureVisible(effortBtn);
    await tester.pumpAndSettle();
    await tester.tap(effortBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Max').last);
    await tester.pumpAndSettle();

    expect(
      find.byKey(
        const ValueKey('delegation-effort-claude-cli:claude-sonnet-5-5-max'),
      ),
      findsOneWidget,
    );

    // Gán Haiku High cho Wave Khó (large) ngay trong dòng #2 của bảng model
    final haikuLargeChip = find.byKey(
      const ValueKey(
        'delegation-wave-claude-cli:claude-haiku-5-5-high-large',
      ),
    );
    await tester.ensureVisible(haikuLargeChip);
    await tester.pumpAndSettle();
    await tester.tap(haikuLargeChip);
    await tester.pumpAndSettle();

    // Lưu cấu hình -> server nhận đúng model đã đổi mức và complexities ngay trong từng rule
    final saveBtn = find.byKey(const Key('delegation-save-button'));
    await tester.ensureVisible(saveBtn);
    await tester.pumpAndSettle();
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    expect(repo.savedSettings, isNotNull);
    expect(
      repo.savedSettings!.models.first.model,
      'claude-cli:claude-sonnet-5-5-max',
    );
    expect(repo.savedSettings!.models.first.complexities, ['medium']);
    expect(
      repo.savedSettings!.models[1].model,
      'claude-cli:claude-haiku-5-5-high',
    );
    expect(repo.savedSettings!.models[1].complexities, ['large']);
    expect(tester.takeException(), isNull);
  });

  for (final size in const [Size(360, 640), Size(320, 568)]) {
    testWidgets(
      'mobile ${size.width.toInt()}x${size.height.toInt()}: tên model đầy đủ, 3 chip Wave cùng hàng và không tràn',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final repo = _FakeDelegationRepo(
          available: const [
            'agy:gemini-4-neon-medium',
            'agy:gemini-4-neon-high',
            'claude-cli:claude-sonnet-5-5-medium',
            'claude-cli:claude-sonnet-5-5-high',
            'codex:gpt-6.2-sol-high',
          ],
          settings: const DelegationSettings(
            enabled: true,
            maxDepth: 2,
            maxSubagents: 10,
            models: [
              DelegationModelRule(
                model: 'agy:gemini-4-neon-high',
                roleHint: 'coder, frontend',
                maxConcurrent: 2,
                complexities: ['medium'],
              ),
              DelegationModelRule(
                model: 'claude-cli:claude-sonnet-5-5-high',
                roleHint: 'coder',
                maxConcurrent: 2,
                complexities: ['small', 'medium'],
              ),
            ],
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: const Color(0xFF4C8DFF),
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: DelegationSettingsSection(
                serverAddress: 'localhost:8787',
                repository: repo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Nút Lưu cấu hình ghim sẵn ở đáy, bấm được ngay không cần cuộn
        expect(find.byKey(const Key('delegation-save-button')), findsOneWidget);

        // Cuộn xuống thẻ model #1 và kiểm tra không bị bóp hẹp
        final rule1 = find.byKey(
          const ValueKey('delegation-rule-agy:gemini-4-neon-high'),
        );
        await tester.scrollUntilVisible(
          rule1,
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        final claudeRule = find.byKey(
          const ValueKey('delegation-rule-claude-cli:claude-sonnet-5-5-high'),
        );
        await tester.scrollUntilVisible(
          claudeRule,
          250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        final claudeName = find.text('Claude Sonnet 5.5');
        expect(claudeName, findsOneWidget);
        // Tên model phải có độ rộng đủ đọc (trước đây bị ép còn < 40px)
        expect(tester.getSize(claudeName).width, greaterThan(120));

        // 3 chip Wave (Dễ, Vừa, Khó) nằm trên cùng một hàng ngang
        final wSmall = find.byKey(
          const ValueKey(
            'delegation-wave-claude-cli:claude-sonnet-5-5-high-small',
          ),
        );
        final wMedium = find.byKey(
          const ValueKey(
            'delegation-wave-claude-cli:claude-sonnet-5-5-high-medium',
          ),
        );
        final wLarge = find.byKey(
          const ValueKey(
            'delegation-wave-claude-cli:claude-sonnet-5-5-high-large',
          ),
        );
        expect(wSmall, findsOneWidget);
        expect(wMedium, findsOneWidget);
        expect(wLarge, findsOneWidget);
        final ySmall = tester.getTopLeft(wSmall).dy;
        expect((tester.getTopLeft(wMedium).dy - ySmall).abs(), lessThan(2));
        expect((tester.getTopLeft(wLarge).dy - ySmall).abs(), lessThan(2));

        // Mở sheet Thêm model trên màn hẹp không tràn
        final addBtn = find.byKey(const Key('delegation-add-model-button'));
        await tester.scrollUntilVisible(
          addBtn,
          -250,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(addBtn);
        await tester.pumpAndSettle();
        expect(find.text('Thêm model điều phối'), findsOneWidget);
        expect(tester.takeException(), isNull);
        Navigator.of(tester.element(find.text('Thêm model điều phối'))).pop();
        await tester.pumpAndSettle();

        // Bấm Lưu cấu hình ghim ở đáy
        await tester.tap(find.byKey(const Key('delegation-save-button')));
        await tester.pumpAndSettle();
        expect(repo.savedSettings, isNotNull);
        expect(find.text('Đã lưu cấu hình điều phối model.'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
