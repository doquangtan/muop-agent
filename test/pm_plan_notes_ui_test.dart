import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

const _desktop = Size(1400, 900);
const _mobile = Size(360, 640);
const _tiny = Size(320, 568);

PmPlanTask _task(
  String id, {
  String status = 'planned',
  String note = '',
  String noteStatus = '',
  String reply = '',
}) => PmPlanTask(
  id: id,
  title: 'Việc $id',
  role: 'worker',
  prompt: 'p',
  status: status,
  assignedModel: 'claude-cli:claude-haiku-5-5-low',
  userNote: note,
  noteStatus: noteStatus,
  coordinatorReply: reply,
);

PmPlan _plan({
  String status = 'pending_approval',
  List<PmPlanTask>? tasks,
  int revision = 0,
  bool revisionRequested = false,
}) => PmPlan(
  planId: 'p1',
  rootConversationId: 'c1',
  parentConversationId: 'c1',
  projectPath: '/tmp/demo',
  goal: 'Mục tiêu thử nghiệm',
  status: status,
  revision: revision,
  revisionRequested: revisionRequested,
  tasks: tasks ?? [_task('T1'), _task('T2')],
);

class _FakeRepo extends DelegationRepository {
  _FakeRepo(this.plan);

  PmPlan plan;
  Completer<void>? noteGate;
  Completer<void>? revisionGate;
  String? noteError;
  String? revisionError;
  final notes = <({String task, String note})>[];
  int revisionCalls = 0;
  int fetchPlanCalls = 0;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async {
    fetchPlanCalls++;
    return plan;
  }

  @override
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async => const PmEventsResponse(ok: true);

  @override
  Future<List<String>> fetchAvailableModels(String address) async => const [];

  @override
  Future<({PmPlan? plan, String? error})> setTaskNote(
    String address, {
    required String planId,
    required String planTaskId,
    required String note,
  }) async {
    notes.add((task: planTaskId, note: note));
    final gate = noteGate;
    if (gate != null) await gate.future;
    if (noteError != null) return (plan: null, error: noteError);
    plan = _plan(
      tasks: [
        for (final t in plan.tasks)
          t.id == planTaskId
              ? _task(t.id, note: note, noteStatus: note.isEmpty ? '' : 'open')
              : t,
      ],
      revision: plan.revision,
    );
    return (plan: plan, error: null);
  }

  @override
  Future<({PmPlan? plan, String? error})> requestRevision(
    String address, {
    required String planId,
    String generalNote = '',
  }) async {
    revisionCalls++;
    final gate = revisionGate;
    if (gate != null) await gate.future;
    if (revisionError != null) return (plan: null, error: revisionError);
    plan = _plan(
      tasks: plan.tasks,
      revision: plan.revision,
      revisionRequested: true,
    );
    return (plan: plan, error: null);
  }
}

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
}

ThemeData _theme() => buildAppTheme(
  seedColor: const Color(0xFF4C8DFF),
  brightness: Brightness.dark,
);

Future<void> _pumpMap(WidgetTester tester, _FakeRepo repo) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: _theme(),
      home: PmPlanMapScreen(
        serverAddress: 'localhost:8787',
        initialPlan: repo.plan,
        repository: repo,
        planStream: const Stream<dynamic>.empty(),
        childStream: const Stream<dynamic>.empty(),
        eventStream: const Stream<dynamic>.empty(),
        connectEvents: const Stream<void>.empty(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpBanner(WidgetTester tester, _FakeRepo repo) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: _theme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: PmPlanBannerCard(
            serverAddress: 'localhost:8787',
            conversationId: 'c1',
            initialPlan: repo.plan,
            repository: repo,
            planStream: const Stream<dynamic>.empty(),
            eventStream: const Stream<dynamic>.empty(),
            connectEvents: const Stream<void>.empty(),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pump();
  await tester.tap(f);
}

/// Mở danh sách ghi chú, bấm Ghi chú của T1, gõ [text].
Future<void> _openEditor(WidgetTester tester, String text) async {
  await _tap(tester, find.byKey(const Key('pm-notes-toggle')));
  await tester.pumpAndSettle();
  await _tap(tester, find.byKey(const Key('pm-note-btn-T1')));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('pm-note-field-T1')), text);
  await tester.pump();
}

PmEvent _ev(int seq, String kind, [Map<String, dynamic> payload = const {}]) =>
    PmEvent(
      seq: seq,
      parentConversationId: 'c1',
      planId: 'p1',
      kind: kind,
      createdAt: '2026-12-25T10:00:00Z',
      payload: payload,
    );

void main() {
  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? 'mobile 360x640' : 'desktop';

    group('sơ đồ PM — ghi chú từng bước ($tag)', () {
      testWidgets('ghi chú → đang lưu → hiện sau khi máy chủ xác nhận', (
        tester,
      ) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan())..noteGate = Completer<void>();
        await _pumpMap(tester, repo);
        await _openEditor(tester, '  Tách hai hàm  ');

        await _tap(tester, find.byKey(const Key('pm-note-save-T1')));
        await tester.pump(const Duration(milliseconds: 50));

        // Phản hồi ngay: nhãn bận, nút khóa; dữ liệu chưa đổi (chưa có chip ghi chú).
        expect(find.text('Đang lưu…'), findsOneWidget);
        final save = tester.widget<FilledButton>(
          find.byKey(const Key('pm-note-save-T1')),
        );
        expect(save.onPressed, isNull);
        expect(
          tester
              .widget<TextButton>(find.byKey(const Key('pm-note-cancel-T1')))
              .onPressed,
          isNull,
        );
        expect(find.byKey(const Key('pm-note-chip-T1')), findsNothing);
        expect(repo.notes.single, (task: 'T1', note: 'Tách hai hàm'));

        repo.noteGate!.complete();
        await tester.pumpAndSettle();

        expect(find.text('Đang lưu…'), findsNothing);
        expect(find.byKey(const Key('pm-note-chip-T1')), findsOneWidget);
        expect(find.text('Tách hai hàm'), findsOneWidget);
        expect(find.byKey(const Key('pm-note-field-T1')), findsNothing);
        // Đối soát bằng GET sau khi lưu.
        expect(repo.fetchPlanCalls, greaterThanOrEqualTo(2));
        expect(tester.takeException(), isNull);
      });

      testWidgets('lỗi lưu hiện tiếng Việt, mở khóa và giữ ô nhập', (
        tester,
      ) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan())
          ..noteError = 'Kế hoạch không còn chờ duyệt.';
        await _pumpMap(tester, repo);
        await _openEditor(tester, 'Ghi chú lỗi');

        await _tap(tester, find.byKey(const Key('pm-note-save-T1')));
        await tester.pumpAndSettle();

        expect(find.text('Kế hoạch không còn chờ duyệt.'), findsOneWidget);
        expect(find.byKey(const Key('pm-note-field-T1')), findsOneWidget);
        expect(find.text('Đang lưu…'), findsNothing);
        expect(
          tester
              .widget<FilledButton>(find.byKey(const Key('pm-note-save-T1')))
              .onPressed,
          isNotNull,
        );
        expect(find.byKey(const Key('pm-note-chip-T1')), findsNothing);
      });

      testWidgets(
        'gửi ghi chú cho điều phối viên → đang gửi → trạng thái chờ',
        (tester) async {
          _setSize(tester, size);
          final repo = _FakeRepo(
            _plan(
              tasks: [
                _task('T1', note: 'Tách hai hàm', noteStatus: 'open'),
                _task('T2'),
              ],
            ),
          )..revisionGate = Completer<void>();
          await _pumpMap(tester, repo);

          // Còn ghi chú mở: cảnh báo nhỏ, vẫn có nút Duyệt.
          expect(find.byKey(const Key('pm-notes-warning')), findsOneWidget);
          expect(find.byKey(const Key('pm-plan-map-approve')), findsOneWidget);

          await _tap(tester, find.byKey(const Key('pm-plan-map-send-notes')));
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.text('Đang gửi ghi chú…'), findsOneWidget);
          expect(find.byKey(const Key('pm-plan-map-send-notes')), findsNothing);
          expect(find.byKey(const Key('pm-revision-waiting')), findsNothing);

          repo.revisionGate!.complete();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 300));

          expect(repo.revisionCalls, 1);
          expect(find.text('Đang gửi ghi chú…'), findsNothing);
          expect(
            find.text('Đang chờ điều phối viên sửa kế hoạch…'),
            findsOneWidget,
          );
          expect(find.byKey(const Key('pm-plan-map-send-notes')), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );

      testWidgets('không có ghi chú mở thì không có nút gửi yêu cầu', (
        tester,
      ) async {
        _setSize(tester, size);
        await _pumpMap(tester, _FakeRepo(_plan()));
        expect(find.byKey(const Key('pm-plan-map-send-notes')), findsNothing);
        expect(find.byKey(const Key('pm-notes-warning')), findsNothing);
      });

      testWidgets(
        'bước đã xử lý hiện phản hồi điều phối viên và "Đã sửa lần N"',
        (tester) async {
          _setSize(tester, size);
          final repo = _FakeRepo(
            _plan(
              revision: 2,
              tasks: [
                _task(
                  'T1',
                  note: 'Tách hai hàm',
                  noteStatus: 'addressed',
                  reply: 'Đã tách thành hai bước T1 và T2',
                ),
                _task('T2'),
              ],
            ),
          );
          await _pumpMap(tester, repo);
          await _tap(tester, find.byKey(const Key('pm-notes-toggle')));
          await tester.pumpAndSettle();

          expect(find.text('Đã sửa lần 2'), findsOneWidget);
          expect(
            find.text('Điều phối viên đã sửa: Đã tách thành hai bước T1 và T2'),
            findsOneWidget,
          );
          expect(find.text('Đã xử lý'), findsOneWidget);
          expect(find.byKey(const Key('pm-plan-map-send-notes')), findsNothing);
        },
      );

      testWidgets('kế hoạch không chờ duyệt: ẩn nút Ghi chú và thanh ghi chú', (
        tester,
      ) async {
        _setSize(tester, size);
        await _pumpMap(tester, _FakeRepo(_plan(status: 'executing')));
        expect(find.byKey(const Key('pm-notes-toggle')), findsNothing);
        expect(find.byKey(const Key('pm-note-btn-T1')), findsNothing);
        expect(find.byKey(const Key('pm-plan-map-send-notes')), findsNothing);
      });
    });

    group('banner kế hoạch — ghi chú từng bước ($tag)', () {
      testWidgets('ghi chú → đang lưu → hiện; xóa ghi chú', (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(_plan())..noteGate = Completer<void>();
        await _pumpBanner(tester, repo);
        await _openEditor(tester, 'Thêm bước kiểm thử');

        await _tap(tester, find.byKey(const Key('pm-note-save-T1')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Đang lưu…'), findsOneWidget);
        expect(find.byKey(const Key('pm-note-chip-T1')), findsNothing);

        repo.noteGate!.complete();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pm-note-chip-T1')), findsOneWidget);
        expect(find.text('Thêm bước kiểm thử'), findsOneWidget);
        // Tiêu đề bước có ghi chú được đếm.
        expect(find.text('Ghi chú theo bước (1)'), findsOneWidget);

        // Xóa ghi chú: gửi note rỗng.
        repo.noteGate = null;
        await _tap(tester, find.byKey(const Key('pm-note-btn-T1')));
        await tester.pumpAndSettle();
        await _tap(tester, find.byKey(const Key('pm-note-clear-T1')));
        await tester.pumpAndSettle();
        expect(repo.notes.last, (task: 'T1', note: ''));
        expect(find.byKey(const Key('pm-note-chip-T1')), findsNothing);
      });

      testWidgets('gửi yêu cầu sửa → đang gửi → đang chờ điều phối viên', (
        tester,
      ) async {
        _setSize(tester, size);
        final repo = _FakeRepo(
          _plan(
            tasks: [
              _task('T1', note: 'Tách hai hàm', noteStatus: 'open'),
              _task('T2'),
            ],
          ),
        )..revisionGate = Completer<void>();
        await _pumpBanner(tester, repo);

        expect(find.byKey(const Key('pm-notes-warning')), findsOneWidget);
        await _tap(tester, find.byKey(const Key('pm-plan-send-notes-btn')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Đang gửi…'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const Key('pm-plan-approve-btn')), findsNothing);

        repo.revisionGate!.complete();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.text('Đang chờ điều phối viên sửa kế hoạch…'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('pm-plan-send-notes-btn')), findsNothing);
        // Vẫn duyệt được trong lúc chờ.
        expect(find.byKey(const Key('pm-plan-approve-btn')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('lỗi gửi yêu cầu hiện tiếng Việt và mở khóa', (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(
          _plan(
            tasks: [_task('T1', note: 'x', noteStatus: 'open')],
          ),
        )..revisionError = 'Không gửi được yêu cầu sửa kế hoạch.';
        await _pumpBanner(tester, repo);
        await _tap(tester, find.byKey(const Key('pm-plan-send-notes-btn')));
        await tester.pumpAndSettle();
        expect(
          find.text('Không gửi được yêu cầu sửa kế hoạch.'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('pm-plan-send-notes-btn')), findsOneWidget);
        expect(find.text('Đang gửi…'), findsNothing);
      });

      testWidgets('bước đã xử lý hiện phản hồi điều phối viên', (tester) async {
        _setSize(tester, size);
        final repo = _FakeRepo(
          _plan(
            revision: 1,
            tasks: [
              _task(
                'T1',
                note: 'Tách hai hàm',
                noteStatus: 'addressed',
                reply: 'Đã tách',
              ),
            ],
          ),
        );
        await _pumpBanner(tester, repo);
        await _tap(tester, find.byKey(const Key('pm-notes-toggle')));
        await tester.pumpAndSettle();
        expect(find.text('Điều phối viên đã sửa: Đã tách'), findsOneWidget);
        expect(find.text('Đã sửa lần 1'), findsOneWidget);
      });

      testWidgets('kế hoạch đang chạy: không có nút Ghi chú', (tester) async {
        _setSize(tester, size);
        await _pumpBanner(tester, _FakeRepo(_plan(status: 'executing')));
        expect(find.byKey(const Key('pm-notes-toggle')), findsNothing);
        expect(find.byKey(const Key('pm-plan-send-notes-btn')), findsNothing);
      });
    });
  }

  for (final entry in {'banner': true, 'sơ đồ': false}.entries) {
    testWidgets(
      'không tràn ở 320x568 khi mở ghi chú và ô nhập (${entry.key})',
      (tester) async {
        _setSize(tester, _tiny);
        final repo = _FakeRepo(
          _plan(
            revision: 1,
            tasks: [
              _task(
                'T1',
                note: 'Một ghi chú khá dài để kiểm tra việc xuống dòng',
                noteStatus: 'open',
              ),
              _task(
                'T2',
                note: 'Đã xử lý',
                noteStatus: 'addressed',
                reply: 'Đã sửa xong theo yêu cầu',
              ),
              _task('T3'),
            ],
          ),
        );
        if (entry.value) {
          await _pumpBanner(tester, repo);
        } else {
          await _pumpMap(tester, repo);
        }
        await _tap(tester, find.byKey(const Key('pm-notes-toggle')));
        await tester.pumpAndSettle();
        await _tap(tester, find.byKey(const Key('pm-note-btn-T3')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('pm-note-field-T3')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'giảm chuyển động: mở ghi chú và đổi trạng thái ngay, không lỗi',
    (tester) async {
      _setSize(tester, _mobile);
      final repo = _FakeRepo(_plan());
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: PmPlanBannerCard(
                  serverAddress: 'localhost:8787',
                  conversationId: 'c1',
                  initialPlan: repo.plan,
                  repository: repo,
                  planStream: const Stream<dynamic>.empty(),
                  eventStream: const Stream<dynamic>.empty(),
                  connectEvents: const Stream<void>.empty(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openEditor(tester, 'Ghi nhanh');
      await _tap(tester, find.byKey(const Key('pm-note-save-T1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pm-note-chip-T1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  group('dòng sự kiện sửa kế hoạch', () {
    testWidgets('plan_revision_requested và plan_revised có nhãn tiếng Việt', (
      tester,
    ) async {
      _setSize(tester, _mobile);
      await tester.pumpWidget(
        MaterialApp(
          theme: _theme(),
          home: Scaffold(
            body: Column(
              children: [
                PmEventRow(event: _ev(1, 'plan_revision_requested')),
                PmEventRow(event: _ev(2, 'plan_revised', {'revision': 2})),
                PmEventRow(event: _ev(3, 'plan_revised')),
              ],
            ),
          ),
        ),
      );
      expect(find.text('Bạn đã gửi ghi chú sửa kế hoạch'), findsOneWidget);
      expect(
        find.text('Điều phối viên đã sửa kế hoạch (lần 2)'),
        findsOneWidget,
      );
      expect(find.text('Điều phối viên đã sửa kế hoạch'), findsOneWidget);
      expect(find.byIcon(Icons.rate_review_outlined), findsOneWidget);
      expect(find.byIcon(Icons.edit_note_rounded), findsNWidgets(2));
    });
  });
}
