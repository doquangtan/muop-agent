import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';

/// Kết quả gọi `GET /api/subagent/detail`.
class SubagentDetailFetchResult {
  const SubagentDetailFetchResult({
    required this.ok,
    this.detail,
    this.error,
  });

  final bool ok;
  final SubagentDetail? detail;
  final String? error;
}

/// Giao tiếp REST & Socket.IO cho `SubagentDetailSheet` (không polling).
class SubagentRepository {
  const SubagentRepository({
    this.delegationRepository = const DelegationRepository(),
  });

  final DelegationRepository delegationRepository;

  /// Đối soát chi tiết đầy đủ sub-agent từ máy chủ (`GET /api/subagent/detail`).
  Future<SubagentDetailFetchResult> fetchDetail(
    String serverAddress, {
    String taskId = '',
    String childId = '',
    String parentId = '',
    String laneId = '',
    String planId = '',
    String planTaskId = '',
  }) async {
    final addr = serverAddress.trim();
    if (addr.isEmpty) {
      return const SubagentDetailFetchResult(
        ok: false,
        error: 'Chưa cấu hình địa chỉ máy chủ.',
      );
    }
    final query = <String, String>{};
    if (taskId.trim().isNotEmpty) query['taskId'] = taskId.trim();
    if (childId.trim().isNotEmpty) query['childId'] = childId.trim();
    if (parentId.trim().isNotEmpty) query['parentId'] = parentId.trim();
    if (laneId.trim().isNotEmpty) query['laneId'] = laneId.trim();
    if (planId.trim().isNotEmpty) query['planId'] = planId.trim();
    if (planTaskId.trim().isNotEmpty) query['planTaskId'] = planTaskId.trim();

    if (query.isEmpty) {
      return const SubagentDetailFetchResult(
        ok: false,
        error: 'Thiếu mã định danh sub-agent để tải chi tiết.',
      );
    }

    try {
      final baseUrl = normalizeBaseUrl(addr);
      final uri = Uri.parse(
        '$baseUrl/api/subagent/detail',
      ).replace(queryParameters: query);
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 12),
      );
      if (reply.status == 404) {
        return const SubagentDetailFetchResult(
          ok: false,
          error: 'Không tìm thấy chi tiết sub-agent trên máy chủ.',
        );
      }
      if (reply.status != 200) {
        final body = reply.text.isNotEmpty ? jsonDecode(reply.text) : null;
        final err = body is Map ? '${body['error'] ?? ''}' : '';
        return SubagentDetailFetchResult(
          ok: false,
          error: err.isNotEmpty
              ? err
              : 'Không tải được chi tiết sub-agent (HTTP ${reply.status}).',
        );
      }
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true || body['detail'] is! Map) {
        return const SubagentDetailFetchResult(
          ok: false,
          error: 'Dữ liệu chi tiết sub-agent không hợp lệ.',
        );
      }
      return SubagentDetailFetchResult(
        ok: true,
        detail: SubagentDetail.fromJson(
          Map<String, dynamic>.from(body['detail'] as Map),
        ),
      );
    } catch (_) {
      return const SubagentDetailFetchResult(
        ok: false,
        error: 'Không kết nối được máy chủ để cập nhật chi tiết sub-agent.',
      );
    }
  }

  Future<String?> cancelTask(String serverAddress, String taskId) =>
      delegationRepository.cancelTask(serverAddress, taskId);

  Future<({PmPlan? plan, String? error})> overridePlanTaskModel(
    String serverAddress, {
    required String planId,
    required String planTaskId,
    required String model,
  }) => delegationRepository.overridePlanTaskModel(
        serverAddress,
        planId: planId,
        planTaskId: planTaskId,
        model: model,
      );

  /// Lắng nghe tiến trình live của worker (`delegation:stream`).
  Stream<PmChildStream> watchChildStream({Stream<dynamic>? rawStream}) {
    final source = rawStream ?? AppDependencies.socket.on('delegation:stream');
    return source
        .map((data) {
          if (data is! Map) return null;
          return PmChildStream.fromJson(Map<String, dynamic>.from(data));
        })
        .where((e) => e != null)
        .cast<PmChildStream>();
  }

  /// Lắng nghe tiến trình live của Coordinator (`chat:stream` + `bridge:chat:stream`).
  Stream<ChatTurnStreamState> watchChatStream({Stream<dynamic>? rawStream}) {
    if (rawStream != null) {
      return rawStream
          .map((data) {
            if (data is ChatTurnStreamState) return data;
            if (data is Map) {
              return ChatTurnStreamState.fromJson(
                Map<String, dynamic>.from(data),
              );
            }
            return null;
          })
          .where((e) => e != null)
          .cast<ChatTurnStreamState>();
    }
    return AppDependencies.chat.chatStream;
  }

  /// Lắng nghe cập nhật kế hoạch PM (`pm:plan:update`).
  Stream<PmPlan> watchPlanUpdate({Stream<dynamic>? rawStream}) {
    final source = rawStream ?? AppDependencies.socket.on('pm:plan:update');
    return source
        .map((data) {
          if (data is! Map) return null;
          final raw = data['plan'];
          if (raw is! Map) return null;
          return PmPlan.fromJson(Map<String, dynamic>.from(raw));
        })
        .where((e) => e != null)
        .cast<PmPlan>();
  }

  /// Lắng nghe cập nhật session (`session:update`) để đối soát bước/file mới của sub-agent.
  Stream<String> watchSessionUpdateIds({Stream<dynamic>? rawStream}) {
    final source = rawStream ?? AppDependencies.socket.on('session:update');
    return source
        .map((data) {
          if (data is! Map) return '';
          final sess = data['session'];
          if (sess is Map) return '${sess['id'] ?? ''}';
          return '${data['id'] ?? data['sessionId'] ?? ''}';
        })
        .where((id) => id.isNotEmpty);
  }

  Stream<void> watchReconnect({Stream<void>? connectEvents}) =>
      connectEvents ?? AppDependencies.socket.connectEvents;
}
