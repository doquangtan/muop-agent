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
  })  : available = const [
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

    expect(find.text('claude-sonnet-5-5'), findsOneWidget);
    expect(find.text('gemini-2.5-pro'), findsOneWidget);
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
}
