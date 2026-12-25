import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

Map<String, dynamic> _task({
  String id = 'T1',
  String? userNote,
  String? noteStatus,
  String? coordinatorReply,
}) => {
  'id': id,
  'title': 'Bước $id',
  'role': 'worker',
  'prompt': 'p',
  'status': 'planned',
  'userNote': ?userNote,
  'noteStatus': ?noteStatus,
  'coordinatorReply': ?coordinatorReply,
};

Map<String, dynamic> _plan({
  String status = 'pending_approval',
  Object? revision,
  Object? revisionRequested,
  List<Map<String, dynamic>>? tasks,
}) => {
  'planId': 'plan-1',
  'rootConversationId': 'root',
  'parentConversationId': 'root',
  'projectPath': '/p',
  'goal': 'g',
  'status': status,
  'revision': ?revision,
  'revisionRequested': ?revisionRequested,
  'tasks': tasks ?? [_task()],
};

/// Máy chủ giả: ghi lại request (method, path, body) và trả về một phản hồi cố định.
class _RecordingServer {
  _RecordingServer._(this.server);

  final HttpServer server;
  final List<({String method, String path, Map<String, dynamic> body})>
  requests = [];
  int status = 200;
  Map<String, dynamic> response = const {};

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  static Future<_RecordingServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final rec = _RecordingServer._(server);
    unawaited(() async {
      await for (final req in server) {
        final raw = await utf8.decoder.bind(req).join();
        final body = raw.isEmpty
            ? <String, dynamic>{}
            : Map<String, dynamic>.from(jsonDecode(raw) as Map);
        rec.requests.add((
          method: req.method,
          path: req.uri.path,
          body: body,
        ));
        req.response
          ..statusCode = rec.status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(rec.response));
        await req.response.close();
      }
    }());
    return rec;
  }
}

void main() {
  group('PmPlanTask: ghi chú theo bước', () {
    test('plan cũ không có trường mới: mặc định rỗng và không có ghi chú mở', () {
      final task = PmPlanTask.fromJson(_task());
      expect(task.userNote, '');
      expect(task.noteStatus, '');
      expect(task.coordinatorReply, '');
      expect(task.hasOpenNote, isFalse);
    });

    test('null hoặc sai kiểu ở trường mới không làm vỡ parse', () {
      final task = PmPlanTask.fromJson({
        'id': 'T2',
        'title': 'x',
        'userNote': null,
        'noteStatus': null,
        'coordinatorReply': 12,
      });
      expect(task.userNote, '');
      expect(task.noteStatus, '');
      expect(task.coordinatorReply, '12');
      expect(task.hasOpenNote, isFalse);
    });

    test('đọc đủ ba trường mới từ payload', () {
      final task = PmPlanTask.fromJson(
        _task(
          userNote: 'Tách hàm này',
          noteStatus: 'addressed',
          coordinatorReply: 'Đã tách thành hai hàm',
        ),
      );
      expect(task.userNote, 'Tách hàm này');
      expect(task.noteStatus, 'addressed');
      expect(task.coordinatorReply, 'Đã tách thành hai hàm');
      expect(task.hasOpenNote, isFalse);
    });

    test('hasOpenNote chỉ đúng khi open và có nội dung ghi chú', () {
      expect(
        PmPlanTask.fromJson(
          _task(userNote: 'a', noteStatus: 'open'),
        ).hasOpenNote,
        isTrue,
      );
      expect(
        PmPlanTask.fromJson(_task(userNote: '', noteStatus: 'open')).hasOpenNote,
        isFalse,
      );
      expect(
        PmPlanTask.fromJson(
          _task(userNote: 'a', noteStatus: ''),
        ).hasOpenNote,
        isFalse,
      );
    });
  });

  group('PmPlan: revision và openNotes', () {
    test('plan cũ không có revision: mặc định 0, false, không có ghi chú mở', () {
      final plan = PmPlan.fromJson(_plan());
      expect(plan.revision, 0);
      expect(plan.revisionRequested, isFalse);
      expect(plan.openNotes, isEmpty);
    });

    test('revisionRequested sai kiểu (chuỗi) coi là false', () {
      final plan = PmPlan.fromJson(_plan(revisionRequested: 'true'));
      expect(plan.revisionRequested, isFalse);
    });

    test('đọc revision và revisionRequested', () {
      final plan = PmPlan.fromJson(
        _plan(revision: 2, revisionRequested: true),
      );
      expect(plan.revision, 2);
      expect(plan.revisionRequested, isTrue);
    });

    test('openNotes giữ đúng bước open có nội dung, theo thứ tự trong kế hoạch', () {
      final plan = PmPlan.fromJson(
        _plan(
          tasks: [
            _task(id: 'T1', userNote: 'một', noteStatus: 'open'),
            _task(id: 'T2'),
            _task(id: 'T3', userNote: 'ba', noteStatus: 'addressed'),
            _task(id: 'T4', userNote: '', noteStatus: 'open'),
            _task(id: 'T5', userNote: 'năm', noteStatus: 'open'),
          ],
        ),
      );
      expect(plan.openNotes.map((t) => t.id).toList(), ['T1', 'T5']);
    });
  });

  group('Nhãn sự kiện revision', () {
    test('plan_revision_requested và plan_revised có nhãn tiếng Việt riêng', () {
      expect(
        pmEventKindLabel('plan_revision_requested'),
        'Đã yêu cầu sửa kế hoạch',
      );
      expect(pmEventKindLabel('plan_revised'), 'Đã sửa kế hoạch');
    });
  });

  group('DelegationRepository: ghi chú và yêu cầu sửa', () {
    late _RecordingServer rec;

    setUp(() async {
      rec = await _RecordingServer.start();
    });

    tearDown(() async {
      await rec.server.close(force: true);
    });

    test('setTaskNote gọi đúng route task-note và trả plan từ máy chủ', () async {
      rec.response = {'ok': true, 'plan': _plan(tasks: [_task(userNote: 'x', noteStatus: 'open')])};
      final result = await const DelegationRepository().setTaskNote(
        rec.baseUrl,
        planId: 'plan-1',
        planTaskId: 'T1',
        note: 'x',
      );

      expect(result.error, isNull);
      expect(result.plan, isNotNull);
      expect(result.plan!.openNotes.single.id, 'T1');
      expect(rec.requests, hasLength(1));
      expect(rec.requests.single.method, 'POST');
      expect(rec.requests.single.path, '/api/delegation/plan/task-note');
      expect(rec.requests.single.body, {
        'planId': 'plan-1',
        'planTaskId': 'T1',
        'note': 'x',
      });
    });

    test('setTaskNote với note rỗng gửi đúng để xóa ghi chú', () async {
      rec.response = {'ok': true, 'plan': _plan()};
      final result = await const DelegationRepository().setTaskNote(
        rec.baseUrl,
        planId: 'plan-1',
        planTaskId: 'T1',
        note: '',
      );
      expect(result.error, isNull);
      expect(rec.requests.single.body['note'], '');
    });

    test('setTaskNote lỗi 409 trả thông báo tiếng Việt của máy chủ', () async {
      rec.status = 409;
      rec.response = {
        'ok': false,
        'error': 'Kế hoạch đã được duyệt, không ghi chú được nữa.',
      };
      final result = await const DelegationRepository().setTaskNote(
        rec.baseUrl,
        planId: 'plan-1',
        planTaskId: 'T1',
        note: 'x',
      );
      expect(result.plan, isNull);
      expect(result.error, 'Kế hoạch đã được duyệt, không ghi chú được nữa.');
    });

    test('setTaskNote lỗi không có thông báo dùng câu mặc định', () async {
      rec.status = 500;
      rec.response = {'ok': false};
      final result = await const DelegationRepository().setTaskNote(
        rec.baseUrl,
        planId: 'plan-1',
        planTaskId: 'T1',
        note: 'x',
      );
      expect(result.plan, isNull);
      expect(result.error, 'Không lưu được ghi chú cho bước này.');
    });

    test('requestRevision gọi đúng route request-revision kèm ghi chú chung', () async {
      rec.response = {
        'ok': true,
        'plan': _plan(revision: 0, revisionRequested: true),
      };
      final result = await const DelegationRepository().requestRevision(
        rec.baseUrl,
        planId: 'plan-1',
        generalNote: 'Rút gọn kế hoạch',
      );

      expect(result.error, isNull);
      expect(result.plan!.revisionRequested, isTrue);
      expect(rec.requests, hasLength(1));
      expect(rec.requests.single.method, 'POST');
      expect(rec.requests.single.path, '/api/delegation/plan/request-revision');
      expect(rec.requests.single.body, {
        'planId': 'plan-1',
        'generalNote': 'Rút gọn kế hoạch',
      });
    });

    test('requestRevision mặc định gửi generalNote rỗng', () async {
      rec.response = {'ok': true, 'plan': _plan()};
      await const DelegationRepository().requestRevision(
        rec.baseUrl,
        planId: 'plan-1',
      );
      expect(rec.requests.single.body, {'planId': 'plan-1', 'generalNote': ''});
    });

    test('requestRevision lỗi 400 (không có ghi chú) trả thông báo của máy chủ', () async {
      rec.status = 400;
      rec.response = {
        'ok': false,
        'error': 'Chưa có ghi chú nào để gửi. Hãy ghi chú ít nhất một bước hoặc nhập yêu cầu chung.',
      };
      final result = await const DelegationRepository().requestRevision(
        rec.baseUrl,
        planId: 'plan-1',
      );
      expect(result.plan, isNull);
      expect(
        result.error,
        'Chưa có ghi chú nào để gửi. Hãy ghi chú ít nhất một bước hoặc nhập yêu cầu chung.',
      );
    });

    test('mất kết nối trả thông báo chung, không ném ngoại lệ', () async {
      // Đóng máy chủ trước khi gọi để kết nối bị từ chối.
      final port = rec.server.port;
      await rec.server.close(force: true);
      final dead = 'http://127.0.0.1:$port';

      final note = await const DelegationRepository().setTaskNote(
        dead,
        planId: 'plan-1',
        planTaskId: 'T1',
        note: 'x',
      );
      expect(note.plan, isNull);
      expect(note.error, 'Không kết nối được máy chủ. Thử lại sau.');

      final revision = await const DelegationRepository().requestRevision(
        dead,
        planId: 'plan-1',
      );
      expect(revision.plan, isNull);
      expect(revision.error, 'Không kết nối được máy chủ. Thử lại sau.');
    });
  });
}
