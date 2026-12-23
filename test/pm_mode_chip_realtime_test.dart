import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_mode_chip.dart';

const _desktop = Size(1400, 900);
const _mobile = Size(360, 640);

class _RealtimePmRepo extends DelegationRepository {
  _RealtimePmRepo({required this.statusByConv});

  final Map<String, PmModeStatus> statusByConv;
  final List<String> fetchedIds = [];

  @override
  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    fetchedIds.add(conversationId);
    return statusByConv[conversationId];
  }
}

PmModeStatus _pmStatus(
  String cid, {
  String? rootId,
  required int used,
  int maxSub = 6,
  PmModeLock? lock,
}) => PmModeStatus(
  conversationId: cid,
  rootConversationId: rootId ?? cid,
  enabled: true,
  featureEnabled: true,
  configuredModelCount: 2,
  depth: 0,
  maxDepth: 2,
  usedSubagents: used,
  maxSubagents: maxSub,
  remainingSubagents: (maxSub - used).clamp(0, maxSub),
  runningSubagents: used,
  maxConcurrentTotal: 2,
  lock: lock,
);

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

ThemeData _theme() => buildAppTheme(
  seedColor: const Color(0xFF4C8DFF),
  brightness: Brightness.dark,
);

void main() {
  test('pmEventMatchesConversations & delegationUpdateMatchesConversations lọc theo root/parent', () {
    expect(
      pmEventMatchesConversations({
        'parentConversationId': 'root-1',
        'event': {'kind': 'task_started'},
      }, const ['c1', 'root-1']),
      isTrue,
    );
    expect(
      pmEventMatchesConversations({
        'parentConversationId': 'other',
        'event': {'kind': 'task_started'},
      }, const ['c1', 'root-1']),
      isFalse,
    );
    expect(
      delegationUpdateMatchesConversations({
        'rootConversationId': 'root-1',
        'taskId': 't1',
        'status': 'running',
      }, const ['c1', 'root-1']),
      isTrue,
    );
    expect(
      delegationUpdateMatchesConversations({
        'rootConversationId': 'other',
        'taskId': 't1',
        'status': 'running',
      }, const ['c1', 'root-1']),
      isFalse,
    );
  });

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? '360x640' : 'desktop';

    testWidgets(
      'PmModeChip cập nhật PM x/y realtime khi có pm:event & delegation:updated, debounce 300ms ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _RealtimePmRepo(
          statusByConv: {'c1': _pmStatus('c1', rootId: 'root-1', used: 0)},
        );
        final pmEvents = StreamController<dynamic>.broadcast();
        final delegationEvents = StreamController<dynamic>.broadcast();
        final reconnect = StreamController<void>.broadcast();
        addTearDown(pmEvents.close);
        addTearDown(delegationEvents.close);
        addTearDown(reconnect.close);

        PmModeStatus? latestStatus;
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: PmModeChip(
                  serverAddress: 'localhost:8787',
                  conversationId: 'c1',
                  repository: repo,
                  eventStream: pmEvents.stream,
                  delegationStream: delegationEvents.stream,
                  connectEvents: reconnect.stream,
                  onStatusChanged: (s) => latestStatus = s,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('PM 0/6'), findsOneWidget);
        expect(repo.fetchedIds.length, 1);

        // Sự kiện của conversation khác bị bỏ qua.
        pmEvents.add({
          'parentConversationId': 'other-conv',
          'event': {'seq': 1, 'kind': 'task_started'},
        });
        await tester.pump(const Duration(milliseconds: 400));
        expect(repo.fetchedIds.length, 1);

        // Nhiều pm:event sát nhau khớp root của chuỗi chỉ gọi fetch 1 lần (debounce 300ms).
        repo.statusByConv['c1'] = _pmStatus('c1', rootId: 'root-1', used: 2);
        pmEvents.add({
          'parentConversationId': 'root-1',
          'event': {'seq': 2, 'kind': 'task_started'},
        });
        await tester.pump(const Duration(milliseconds: 120));
        expect(repo.fetchedIds.length, 1);
        pmEvents.add({
          'parentConversationId': 'root-1',
          'event': {'seq': 3, 'kind': 'task_started'},
        });
        await tester.pump(const Duration(milliseconds: 200));
        expect(repo.fetchedIds.length, 1);
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pumpAndSettle();
        expect(repo.fetchedIds.length, 2);
        expect(find.text('PM 2/6'), findsOneWidget);
        expect(latestStatus?.usedSubagents, 2);

        // Sự kiện delegation:updated theo root cũng cập nhật chip.
        repo.statusByConv['c1'] = _pmStatus('c1', rootId: 'root-1', used: 1);
        delegationEvents.add({
          'rootConversationId': 'root-1',
          'taskId': 't-1',
          'status': 'completed',
        });
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        expect(repo.fetchedIds.length, 3);
        expect(find.text('PM 1/6'), findsOneWidget);

        // Socket reconnect đối soát ngay lập tức (không chờ debounce).
        repo.statusByConv['c1'] = _pmStatus('c1', rootId: 'root-1', used: 0);
        reconnect.add(null);
        await tester.pump();
        await tester.pumpAndSettle();
        expect(repo.fetchedIds.length, 4);
        expect(find.text('PM 0/6'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'PmModeChip hủy debounce timer và subscription khi đổi conversation hoặc dispose ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _RealtimePmRepo(
          statusByConv: {
            'c1': _pmStatus('c1', used: 0),
            'c2': _pmStatus('c2', used: 3),
          },
        );
        final pmEvents = StreamController<dynamic>.broadcast();
        final delegationEvents = StreamController<dynamic>.broadcast();
        final reconnect = StreamController<void>.broadcast();
        addTearDown(pmEvents.close);
        addTearDown(delegationEvents.close);
        addTearDown(reconnect.close);

        String convId = 'c1';
        late StateSetter outerSetState;
        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  outerSetState = setState;
                  return PmModeChip(
                    serverAddress: 'localhost:8787',
                    conversationId: convId,
                    repository: repo,
                    eventStream: pmEvents.stream,
                    delegationStream: delegationEvents.stream,
                    connectEvents: reconnect.stream,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('PM 0/6'), findsOneWidget);

        // Bắn event cho c1 rồi đổi sang c2 trước khi hết 300ms -> không fetch c1 thừa.
        pmEvents.add({
          'parentConversationId': 'c1',
          'event': {'seq': 1, 'kind': 'task_started'},
        });
        outerSetState(() => convId = 'c2');
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 400));
        expect(repo.fetchedIds, ['c1', 'c2']);
        expect(find.text('PM 3/6'), findsOneWidget);

        // Dispose -> bắn event không còn gọi fetch hay ném lỗi.
        await tester.pumpWidget(const SizedBox.shrink());
        pmEvents.add({
          'parentConversationId': 'c2',
          'event': {'seq': 2, 'kind': 'task_started'},
        });
        delegationEvents.add({
          'rootConversationId': 'c2',
          'taskId': 't1',
          'status': 'completed',
        });
        await tester.pump(const Duration(milliseconds: 400));
        expect(repo.fetchedIds, ['c1', 'c2']);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
