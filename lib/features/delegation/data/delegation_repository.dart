import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

/// Model khả dụng của máy chủ: id (`claude-cli:…`, `agy:…`), nhãn hiển thị theo id và mức suy nghĩ.
/// Model dùng được cho điều phối (PM mode), lấy từ `availableModels` của `/api/meta`.
/// Giữ đủ bốn provider: Claude (`claude-cli:`), agy (`agy:`), Codex (`codex:`) và opencode (`opencode:`).
List<String> delegationModelsFromMeta(Object? raw) {
  if (raw is! List) return const <String>[];
  return raw
      .map((e) => '$e')
      .where(
        (m) =>
            m.startsWith('claude-cli:') ||
            m.startsWith('agy:') ||
            m.startsWith('codex:') ||
            isOpencodeModelId(m),
      )
      .toList();
}

/// Model của các tài khoản sandbox (`agySandboxModels`, `claudeSandboxModels`, `codexSandboxModels` của
/// `/api/meta`) ở dạng id có hậu tố tài khoản (`<provider>:<model>@<accountId>`) và nhãn tài khoản theo mã.
/// Rỗng khi chưa có tài khoản nào đăng nhập.
({List<String> models, Map<String, String> accountLabels})
sandboxModelsFromMeta(Object? raw) {
  final models = <String>[];
  final labels = <String, String>{};
  if (raw is List) {
    for (final item in raw) {
      if (item is! Map) continue;
      final account = '${item['accountId'] ?? ''}'.trim();
      final ids = item['modelIds'];
      if (account.isEmpty || ids is! List) continue;
      labels[account] = '${item['label'] ?? ''}'.trim();
      for (final id in ids) {
        final q = qualifySandboxModel('$id', account);
        if (modelSupportsAccount(q) && !models.contains(q)) models.add(q);
      }
    }
  }
  return (models: models, accountLabels: labels);
}

/// Đọc `/api/meta` thành [DelegationModelMeta]: model Claude/agy/Codex chung cộng model của mọi tài khoản
/// sandbox (`agySandboxModels`, `claudeSandboxModels`, `codexSandboxModels`). Cùng một id chỉ xuất hiện một lần.
DelegationModelMeta delegationModelMetaFromBody(Map<dynamic, dynamic> body) {
  final models = <String>[...delegationModelsFromMeta(body['availableModels'])];
  final accountLabels = <String, String>{};
  for (final sandbox in [
    sandboxModelsFromMeta(body['agySandboxModels']),
    sandboxModelsFromMeta(body['claudeSandboxModels']),
    sandboxModelsFromMeta(body['codexSandboxModels']),
  ]) {
    for (final m in sandbox.models) {
      if (!models.contains(m)) models.add(m);
    }
    accountLabels.addAll(sandbox.accountLabels);
  }
  final labels = <String, String>{};
  final rawLabels = body['modelLabels'];
  if (rawLabels is Map) {
    rawLabels.forEach((k, v) => labels['$k'] = '$v');
  }
  final rawEfforts = body['effortLevels'];
  final efforts = rawEfforts is List
      ? [for (final e in rawEfforts) '$e']
      : const <String>[];
  return DelegationModelMeta(
    models: models,
    labels: labels,
    effortLevels: efforts,
    accountLabels: accountLabels,
  );
}

class DelegationModelMeta {
  const DelegationModelMeta({
    this.models = const [],
    this.labels = const {},
    this.effortLevels = const [],
    this.accountLabels = const {},
  });

  /// Model dùng được, gồm cả model của tài khoản sandbox (id có hậu tố `@<tài khoản>`)
  final List<String> models;
  final Map<String, String> labels;
  final List<String> effortLevels;

  /// Nhãn tài khoản sandbox (agy, Claude, Codex) theo mã (ví dụ `sb-1` → `Dev`)
  final Map<String, String> accountLabels;
}

/// Giao tiếp REST với `/api/delegation/*` trên Rust server.
class DelegationRepository {
  const DelegationRepository();

  /// Các kế hoạch PM của một conversation (cha của sub-agent), mới nhất trước.
  /// Lỗi mạng hoặc máy chủ trả lỗi thì trả danh sách rỗng, không ném ngoại lệ.
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async {
    final cid = parentConversationId.trim();
    if (cid.isEmpty) return const <PmPlan>[];
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/delegation/plan')
          .replace(queryParameters: {'parentId': cid});
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return const <PmPlan>[];
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true || body['plans'] is! List) {
        return const <PmPlan>[];
      }
      return [
        for (final item in body['plans'] as List)
          if (item is Map) PmPlan.fromJson(Map<String, dynamic>.from(item)),
      ];
    } catch (_) {
      return const <PmPlan>[];
    }
  }

  Future<DelegationSettings?> fetchSettings(String address) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/delegation/settings'),
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return null;
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true || body['settings'] is! Map) {
        return null;
      }
      return DelegationSettings.fromJson(
        Map<String, dynamic>.from(body['settings'] as Map),
      );
    } catch (_) {
      return null;
    }
  }

  /// Trả về `null` khi lưu thành công, hoặc thông báo lỗi tiếng Việt.
  Future<String?> saveSettings(
    String address,
    DelegationSettings settings,
  ) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'PUT',
        Uri.parse('$baseUrl/api/delegation/settings'),
        json: settings.toJson(),
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return err.isNotEmpty ? err : 'Không lưu được cấu hình điều phối';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }

  Future<List<String>> fetchAvailableModels(String address) async =>
      (await fetchModelMeta(address)).models;

  /// Model Claude/agy khả dụng, nhãn hiển thị và danh sách mức suy nghĩ, từ `/api/meta`.
  /// Lỗi thì trả giá trị rỗng, không ném ngoại lệ.
  Future<DelegationModelMeta> fetchModelMeta(String address) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/meta'),
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return const DelegationModelMeta();
      final body = jsonDecode(reply.text);
      if (body is! Map) return const DelegationModelMeta();
      return delegationModelMetaFromBody(body);
    } catch (_) {
      return const DelegationModelMeta();
    }
  }

  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    if (conversationId.trim().isEmpty) return null;
    return _fetchPmModeStatus(address, conversationId);
  }

  /// Tính năng PM Mode có bật trong Cài đặt → Điều phối model không (cho chat mới, chưa có conversation).
  /// `null` khi không hỏi được máy chủ.
  Future<bool?> fetchPmFeatureEnabled(String address) async =>
      (await _fetchPmModeStatus(address, ''))?.featureEnabled;

  Future<PmModeStatus?> _fetchPmModeStatus(
    String address,
    String conversationId,
  ) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/delegation/pm-mode')
          .replace(queryParameters: {'conversationId': conversationId});
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 10),
      );
      if (reply.status != 200) return null;
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true || body['status'] is! Map) {
        return null;
      }
      return PmModeStatus.fromJson(
        Map<String, dynamic>.from(body['status'] as Map),
      );
    } catch (_) {
      return null;
    }
  }

  Future<String?> setPmMode(
    String address, {
    required String conversationId,
    required bool enabled,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'PUT',
        Uri.parse('$baseUrl/api/delegation/pm-mode'),
        json: {'conversationId': conversationId, 'enabled': enabled},
        timeout: const Duration(seconds: 10),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return err.isNotEmpty ? err : 'Không đổi được PM Mode';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }

  Future<String?> cancelTask(String address, String taskId) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/cancel'),
        json: {'taskId': taskId},
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return err.isNotEmpty ? err : 'Không hủy được sub-agent';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }

  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    final query = (planId != null && planId.isNotEmpty)
        ? {'planId': planId}
        : {'parentId': parentConversationId ?? ''};
    if (query.values.first.trim().isEmpty) return null;
    try {
      final uri = Uri.parse('$baseUrl/api/delegation/plan')
          .replace(queryParameters: query);
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return null;
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true || body['plan'] is! Map) {
        return null;
      }
      return PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map));
    } catch (_) {
      return null;
    }
  }

  Future<({PmPlan? plan, String? error})> approvePlan(
    String address, {
    required String planId,
    bool? enableAutoApprove,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/plan/approve'),
        json: {'planId': planId, 'enableAutoApprove': ?enableAutoApprove},
        timeout: const Duration(seconds: 15),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không duyệt được kế hoạch PM',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  Future<({PmPlan? plan, String? error})> rejectPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/plan/reject'),
        json: {'planId': planId, 'reason': reason},
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không từ chối được kế hoạch PM',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  /// Hủy kế hoạch đang chạy (`approved`/`executing`/`verifying`/`needs_fix`): máy chủ ngắt mọi
  /// worker con đang chạy rồi đóng kế hoạch `cancelled`. Khác [rejectPlan] (chỉ cho kế hoạch chờ duyệt).
  Future<({PmPlan? plan, String? error})> cancelPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/plan/cancel'),
        json: {'planId': planId, 'reason': reason},
        timeout: const Duration(seconds: 20),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không hủy được kế hoạch PM',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  /// Ghi chú của người dùng cho một bước khi kế hoạch đang chờ duyệt.
  /// `note` rỗng = xóa ghi chú. Trạng thái chỉ đổi theo phản hồi máy chủ (không lạc quan).
  Future<({PmPlan? plan, String? error})> setTaskNote(
    String address, {
    required String planId,
    required String planTaskId,
    required String note,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/plan/task-note'),
        json: {'planId': planId, 'planTaskId': planTaskId, 'note': note},
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}'.trim() : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không lưu được ghi chú cho bước này.',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  /// Yêu cầu điều phối viên sửa kế hoạch đang chờ duyệt, kèm các ghi chú đang mở.
  /// `generalNote` là yêu cầu chung (có thể rỗng nếu đã có ghi chú theo bước).
  Future<({PmPlan? plan, String? error})> requestRevision(
    String address, {
    required String planId,
    String generalNote = '',
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/plan/request-revision'),
        json: {'planId': planId, 'generalNote': generalNote},
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}'.trim() : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không gửi được yêu cầu sửa kế hoạch.',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  Future<({PmPlan? plan, String? error})> overridePlanTaskModel(
    String address, {
    required String planId,
    required String planTaskId,
    required String model,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'PUT',
        Uri.parse('$baseUrl/api/delegation/plan/task-model'),
        json: {'planId': planId, 'planTaskId': planTaskId, 'model': model},
        timeout: const Duration(seconds: 12),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return (plan: plan, error: null);
      }
      final err = body is Map ? '${body['error'] ?? ''}' : '';
      return (
        plan: null,
        error: err.isNotEmpty ? err : 'Không đổi được model cho task',
      );
    } catch (_) {
      return (plan: null, error: 'Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  /// Dừng điều phối viên PM hiện tại (giữ nguyên worker con) và chuyển sang [model] mới.
  /// Trả về [CoordinatorSwitchResult]; lỗi hoặc timeout trả `ok: false` kèm thông báo tiếng Việt.
  Future<CoordinatorSwitchResult> switchCoordinator(
    String address, {
    required String conversationId,
    required String model,
    String? reason,
    String? clientMessageId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    final trimmedReason = reason?.trim() ?? '';
    final trimmedClientId = clientMessageId?.trim() ?? '';
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/delegation/coordinator/switch'),
        json: {
          'conversationId': conversationId,
          'model': model,
          if (trimmedReason.isNotEmpty) 'reason': trimmedReason,
          if (trimmedClientId.isNotEmpty) 'clientMessageId': trimmedClientId,
        },
        timeout: const Duration(seconds: 35),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        final plan = body['plan'] is Map
            ? PmPlan.fromJson(Map<String, dynamic>.from(body['plan'] as Map))
            : null;
        return CoordinatorSwitchResult(
          ok: true,
          conversationId: '${body['conversationId'] ?? conversationId}',
          model: '${body['model'] ?? model}',
          plan: plan,
          stopped: body['stopped'] == true,
          duplicate: body['duplicate'] == true,
        );
      }
      final err = body is Map ? '${body['error'] ?? ''}'.trim() : '';
      return CoordinatorSwitchResult(
        ok: false,
        error: err.isNotEmpty ? err : 'Không đổi được điều phối viên.',
      );
    } on TimeoutException {
      return const CoordinatorSwitchResult(
        ok: false,
        error: 'Quá thời gian chờ máy chủ đổi điều phối viên. Đã kiểm tra lại trạng thái.',
      );
    } catch (_) {
      return const CoordinatorSwitchResult(
        ok: false,
        error: 'Không kết nối được máy chủ. Thử lại sau.',
      );
    }
  }

  /// Đối soát nhật ký sự kiện PM bằng REST (KHÔNG truyền `afterSeq > 0` khi chỉ đọc,
  /// vì `afterSeq` trên server dùng để xác nhận model đã nhận sự kiện).
  Future<PmEventsResponse> fetchEvents(
    String address, {
    required String parentConversationId,
  }) async {
    final cid = parentConversationId.trim();
    if (cid.isEmpty) {
      return const PmEventsResponse(ok: true, events: [], nextSeq: 0);
    }
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/delegation/events').replace(
        queryParameters: {
          'parentId': cid,
          'afterSeq': '0',
          'timeoutSecs': '0',
          'peek': 'true',
        },
      );
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) {
        return const PmEventsResponse(
          ok: false,
          error: 'Không tải được nhật ký sự kiện PM.',
        );
      }
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true) {
        final err = body is Map ? '${body['error'] ?? ''}' : '';
        return PmEventsResponse(
          ok: false,
          error: err.isNotEmpty ? err : 'Không tải được nhật ký sự kiện PM.',
        );
      }
      final rawEvents = body['events'];
      final events = <PmEvent>[];
      if (rawEvents is List) {
        for (final item in rawEvents) {
          if (item is Map) {
            events.add(PmEvent.fromJson(Map<String, dynamic>.from(item)));
          }
        }
      }
      final nextSeq = (body['nextSeq'] as num?)?.toInt() ?? 0;
      return PmEventsResponse(ok: true, events: events, nextSeq: nextSeq);
    } catch (_) {
      return const PmEventsResponse(
        ok: false,
        error: 'Không kết nối được máy chủ. Thử lại sau.',
      );
    }
  }

  /// Lắng nghe sự kiện `pm:event` realtime từ socket (không polling).
  Stream<PmEvent> watchPmEvents({
    required String parentConversationId,
    Stream<dynamic>? rawStream,
  }) {
    final source = rawStream ?? AppDependencies.socket.on('pm:event');
    final target = parentConversationId.trim();
    return source
        .map(
          (data) =>
              parsePmEventSocketPayload(data, parentConversationId: target),
        )
        .where((event) => event != null)
        .cast<PmEvent>();
  }

  /// Lắng nghe `pm:event` khớp một hoặc nhiều conversation (ví dụ conversation hiện tại và root chuỗi).
  Stream<PmEvent> watchPmEventsForConversations({
    required Iterable<String> conversationIds,
    Stream<dynamic>? rawStream,
  }) {
    final source = rawStream ?? AppDependencies.socket.on('pm:event');
    final allowed = {
      for (final id in conversationIds)
        if (id.trim().isNotEmpty) id.trim(),
    };
    return source
        .where(
          (data) =>
              allowed.isEmpty || pmEventMatchesConversations(data, allowed),
        )
        .map((data) => parsePmEventSocketPayload(data))
        .where((event) => event != null)
        .cast<PmEvent>();
  }

  /// Lắng nghe sự kiện `delegation:updated` realtime từ socket (không polling).
  Stream<Map<String, dynamic>> watchDelegationUpdates({
    Iterable<String> conversationIds = const [],
    Stream<dynamic>? rawStream,
  }) {
    final source = rawStream ?? AppDependencies.socket.on('delegation:updated');
    final allowed = {
      for (final id in conversationIds)
        if (id.trim().isNotEmpty) id.trim(),
    };
    return source
        .map((data) => (data is List && data.isNotEmpty) ? data.first : data)
        .where((data) => data is Map)
        .map((data) => Map<String, dynamic>.from(data as Map))
        .where(
          (map) =>
              allowed.isEmpty ||
              delegationUpdateMatchesConversations(map, allowed),
        );
  }

  /// Phát mỗi khi socket vừa kết nối lại để UI đối soát bằng REST GET.
  Stream<void> watchReconnect({Stream<void>? connectEvents}) =>
      connectEvents ?? AppDependencies.socket.connectEvents;
}

/// Kiểm tra payload socket `pm:event` có thuộc một trong [conversationIds] hay không.
bool pmEventMatchesConversations(
  dynamic data,
  Iterable<String> conversationIds,
) {
  final allowed = {
    for (final id in conversationIds)
      if (id.trim().isNotEmpty) id.trim(),
  };
  if (allowed.isEmpty) return false;
  final value = (data is List && data.isNotEmpty) ? data.first : data;
  if (value is! Map) return false;
  final outerParent = '${value['parentConversationId'] ?? ''}'.trim();
  final outerRoot = '${value['rootId'] ?? value['rootConversationId'] ?? ''}'
      .trim();
  if (allowed.contains(outerParent) || allowed.contains(outerRoot)) return true;
  final rawEvent = value['event'];
  final Map? eventMap = rawEvent is Map
      ? rawEvent
      : (value.containsKey('kind') ? value : null);
  if (eventMap == null) return false;
  final innerParent = '${eventMap['parentConversationId'] ?? ''}'.trim();
  final innerRoot =
      '${eventMap['rootId'] ?? eventMap['rootConversationId'] ?? ''}'.trim();
  return allowed.contains(innerParent) || allowed.contains(innerRoot);
}

/// Kiểm tra payload socket `delegation:updated` có thuộc một trong [conversationIds] hay không.
bool delegationUpdateMatchesConversations(
  dynamic data,
  Iterable<String> conversationIds,
) {
  final allowed = {
    for (final id in conversationIds)
      if (id.trim().isNotEmpty) id.trim(),
  };
  if (allowed.isEmpty) return false;
  final value = (data is List && data.isNotEmpty) ? data.first : data;
  if (value is! Map) return false;
  final root = '${value['rootConversationId'] ?? value['rootId'] ?? ''}'.trim();
  final parent = '${value['parentConversationId'] ?? ''}'.trim();
  return allowed.contains(root) || allowed.contains(parent);
}

/// Giải mã payload socket `pm:event` (`{parentConversationId, rootId?, event}`).
/// Nếu [parentConversationId] được truyền và không khớp thì trả `null`.
PmEvent? parsePmEventSocketPayload(
  dynamic data, {
  String? parentConversationId,
}) {
  final value = (data is List && data.isNotEmpty) ? data.first : data;
  if (value is! Map) return null;
  final outerParent = '${value['parentConversationId'] ?? ''}'.trim();
  final outerRoot = '${value['rootId'] ?? value['rootConversationId'] ?? ''}'
      .trim();
  final rawEvent = value['event'];
  final Map<String, dynamic>? eventMap = rawEvent is Map
      ? Map<String, dynamic>.from(rawEvent)
      : (value.containsKey('kind') ? Map<String, dynamic>.from(value) : null);
  if (eventMap == null) return null;
  final parsed = PmEvent.fromJson(eventMap);
  final filter = (parentConversationId ?? '').trim();
  if (filter.isNotEmpty) {
    final matchesOuter = outerParent == filter || outerRoot == filter;
    final matchesInner = parsed.parentConversationId == filter;
    if (!matchesOuter && !matchesInner) return null;
  }
  return parsed;
}

/// Gộp và sắp xếp danh sách sự kiện PM theo `seq` tăng dần, loại bỏ trùng lặp.
List<PmEvent> mergePmEvents(
  Iterable<PmEvent> current,
  Iterable<PmEvent> incoming,
) {
  final byKey = <String, PmEvent>{};
  for (final event in current) {
    byKey[_pmEventDedupKey(event)] = event;
  }
  for (final event in incoming) {
    byKey[_pmEventDedupKey(event)] = event;
  }
  final merged = byKey.values.toList()
    ..sort((a, b) {
      final seqCmp = a.seq.compareTo(b.seq);
      if (seqCmp != 0) return seqCmp;
      return a.createdAt.compareTo(b.createdAt);
    });
  return merged;
}

String _pmEventDedupKey(PmEvent e) => e.seq > 0
    ? 'seq:${e.seq}'
    : '${e.planId}:${e.kind}:${e.taskId}:${e.createdAt}';
