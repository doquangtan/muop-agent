import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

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

  Future<List<String>> fetchAvailableModels(String address) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/meta'),
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return const [];
      final body = jsonDecode(reply.text);
      if (body is! Map) return const [];
      final raw = body['availableModels'];
      if (raw is! List) return const [];
      return raw
          .map((e) => '$e')
          .where((m) => m.startsWith('claude-cli:') || m.startsWith('agy:'))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    if (conversationId.trim().isEmpty) return null;
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/delegation/pm-mode').replace(
        queryParameters: {'conversationId': conversationId},
      );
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
        json: {
          'planId': planId,
          'enableAutoApprove': ?enableAutoApprove,
        },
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
        json: {
          'planId': planId,
          'planTaskId': planTaskId,
          'model': model,
        },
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
}
