import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/asr/data/hybrid_asr_repository.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/presentation/asr_settings_section.dart';

const _serverAddress = 'asr.example.test:8787';
const _local = AsrExecutionMode.local;
const _server = AsrExecutionMode.server;
final _localButton = find.byKey(const Key('asr-mode-local'));
final _serverButton = find.byKey(const Key('asr-mode-server'));

AsrStatus _modelStatus(String code, String label) => AsrStatus.fromJson({
  'language': code,
  'languageLabel': label,
  'ready': true,
  'vadInstalled': true,
  'models': [
    {
      'code': code,
      'label': label,
      'fileName': '$code.tzf',
      'sizeMb': 35.1,
      'installed': true,
    },
  ],
});

class _FakeHybridRepository extends Fake implements HybridAsrRepository {
  _FakeHybridRepository({required this.isLocalSupported})
    : _mode = isLocalSupported ? _local : _server;

  final _localStatus = _modelStatus('vi', 'Tiếng Việt');
  final _serverStatus = _modelStatus('en', 'Tiếng Anh');
  final _modes = StreamController<AsrExecutionMode>.broadcast();
  final _statuses = StreamController<AsrStatus>.broadcast();

  final modeRequests = <({AsrExecutionMode mode, String address})>[];
  final fetches = <({AsrExecutionMode mode, String address})>[];
  Completer<void>? pendingMode;
  AsrExecutionMode _mode;

  @override
  final bool isLocalSupported;

  @override
  AsrExecutionMode get mode => _mode;

  @override
  Stream<AsrExecutionMode> get modeStream => _modes.stream;

  @override
  Stream<AsrStatus> get statusStream => _statuses.stream;

  AsrStatus get _currentStatus =>
      _mode == _local ? _localStatus : _serverStatus;

  @override
  Future<AsrStatus> fetchStatus(String serverAddress) async {
    fetches.add((mode: _mode, address: serverAddress));
    return _currentStatus;
  }

  @override
  Future<void> setMode(
    AsrExecutionMode next, {
    String serverAddress = '',
  }) async {
    modeRequests.add((mode: next, address: serverAddress));
    await pendingMode?.future;
    _mode = next == _local && !isLocalSupported ? _server : next;
    _modes.add(_mode);
    _statuses.add(_currentStatus);
  }

  Future<void> close() async {
    await _modes.close();
    await _statuses.close();
  }
}

Future<void> _openSettings(
  WidgetTester tester,
  _FakeHybridRepository repo,
) async {
  addTearDown(repo.close);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF4C8DFF),
        brightness: Brightness.dark,
      ),
      home: Scaffold(
        body: AsrSettingsSection(
          serverAddress: _serverAddress,
          repository: repo,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(_localButton, findsOneWidget);
  expect(_serverButton, findsOneWidget);
}

void _expectMode(AsrExecutionMode mode) {
  final isLocal = mode == _local;
  final label = isLocal ? 'Cục bộ' : 'Máy chủ';
  final language = isLocal ? 'Tiếng Việt' : 'Tiếng Anh';
  expect(find.byKey(Key('asr-state-ready-${mode.name}')), findsOneWidget);
  expect(find.text('Sẵn sàng · $language · $label'), findsOneWidget);
  expect(find.text('Gói ngôn ngữ ($label)'), findsOneWidget);
  expect(
    find.text(isLocal ? 'Tiếng Việt (vi)' : 'Tiếng Anh (en)'),
    findsOneWidget,
  );
  expect(
    find.text(isLocal ? 'Tiếng Anh (en)' : 'Tiếng Việt (vi)'),
    findsNothing,
  );
}

void main() {
  testWidgets(
    'switches between local and server and refreshes the model list',
    (tester) async {
      final repo = _FakeHybridRepository(isLocalSupported: true);
      await _openSettings(tester, repo);
      _expectMode(_local);

      final pending = Completer<void>();
      repo.pendingMode = pending;
      await tester.tap(_serverButton);
      await tester.pump();
      expect(find.byKey(const Key('asr-mode-busy')), findsOneWidget);
      expect(find.text('Đang chuyển sang Máy chủ…'), findsOneWidget);
      expect(tester.widget<InkWell>(_localButton).onTap, isNull);
      expect(tester.widget<InkWell>(_serverButton).onTap, isNull);
      expect(repo.mode, _local);
      _expectMode(_local);

      pending.complete();
      repo.pendingMode = null;
      await tester.pumpAndSettle();
      expect(repo.mode, _server);
      _expectMode(_server);
      expect(find.byKey(const Key('asr-mode-busy')), findsNothing);
      expect(tester.widget<InkWell>(_localButton).onTap, isNotNull);

      await tester.tap(_localButton);
      await tester.pumpAndSettle();
      expect(repo.mode, _local);
      _expectMode(_local);
      expect(repo.modeRequests, [
        (mode: _server, address: _serverAddress),
        (mode: _local, address: _serverAddress),
      ]);
      expect(repo.fetches, [
        (mode: _local, address: _serverAddress),
        (mode: _server, address: _serverAddress),
        (mode: _local, address: _serverAddress),
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('shows both options and disables local on unsupported devices', (
    tester,
  ) async {
    final repo = _FakeHybridRepository(isLocalSupported: false);
    await _openSettings(tester, repo);
    _expectMode(_server);
    expect(find.textContaining('tự dùng Máy chủ'), findsOneWidget);
    expect(tester.widget<InkWell>(_localButton).onTap, isNull);
    expect(tester.widget<InkWell>(_serverButton).onTap, isNotNull);

    await tester.tap(_localButton);
    await tester.pumpAndSettle();
    expect(repo.mode, _server);
    expect(repo.modeRequests, isEmpty);
    _expectMode(_server);
    expect(tester.takeException(), isNull);
  });
}
