import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';
import 'package:muop_agent/features/trash/domain/trash_repository.dart';

class TrashRepositoryImpl implements TrashRepository {
  @override
  Future<TrashSnapshot?> fetchTrash(String address) async {
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('${normalizeBaseUrl(address)}/api/trash'),
        timeout: const Duration(seconds: 15),
      );
      if (reply.status != 200) return null;
      final map = jsonDecode(reply.text) as Map<String, dynamic>;
      final conversations = (map['conversations'] as List? ?? const [])
          .whereType<Map>()
          .map((m) => TrashConversation.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      final projects = (map['projects'] as List? ?? const [])
          .whereType<Map>()
          .map((m) => TrashProject.fromJson(Map<String, dynamic>.from(m)))
          .toList();
      return TrashSnapshot(conversations: conversations, projects: projects);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ServerActionResult> restore({
    required String address,
    required String kind,
    required String id,
  }) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/trash/restore'),
      {'kind': kind, 'id': id},
      failureMessage: 'Không khôi phục được',
    );
  }

  @override
  Future<ServerActionResult> purge({
    required String address,
    required String kind,
    required String id,
  }) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/trash/purge'),
      {'kind': kind, 'id': id},
      failureMessage: 'Không xóa vĩnh viễn được',
    );
  }

  @override
  Future<ServerActionResult> purgeAll({required String address}) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/trash/purge-all'),
      const {},
      failureMessage: 'Không xóa vĩnh viễn được tất cả',
      timeout: const Duration(minutes: 5),
    );
  }
}
