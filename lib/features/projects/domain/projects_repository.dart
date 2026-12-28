import 'dart:async';

import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

/// Interface (domain) của feature projects. Presentation chỉ phụ thuộc interface này.
abstract class ProjectsRepository {
  Stream<List<ProjectWorkspace>> get projectsUpdateStream;

  Future<CreateProjectResult> createProject({
    required String address,
    required String name,
    String template = 'standard',
    String description = '',
  });

  /// Xóa (ẩn) project và conversation của nó khỏi muop. Thư mục trên máy chủ không bị xóa.
  Future<ServerActionResult> deleteProject({
    required String address,
    required String name,
  });

  /// Ghim hoặc bỏ ghim project lên đầu danh sách sidebar (lưu trên máy chủ, đồng bộ mọi client).
  Future<ServerActionResult> setProjectPinned({
    required String address,
    required String name,
    required bool pinned,
  });

  Future<ProjectAgentsResponse?> fetchProjectAgents({
    required String address,
    String? projectPath,
    String? projectName,
  });

  /// Skill, agent và command của Claude Code. [accountId] rỗng/null = tài khoản chính (Main);
  /// khác rỗng = tài khoản sandbox Claude đó (máy chủ đọc extension trong HOME của tài khoản).
  Future<List<CustomAgentSpec>?> fetchClaudeExtensions({
    required String address,
    String? projectPath,
    String? accountId,
  });

  /// Tool MCP của máy chủ (`/api/mcp/tools`) cho menu "/" của app
  Future<List<CustomAgentSpec>?> fetchMcpTools({required String address});

  Future<GitPushResponse> gitPush({
    required String address,
    required String projectPath,
    String branch = '',
  });

  Future<GitHistoryResponse> fetchGitHistory({
    required String address,
    required String projectPath,
    String? branch,
    int limit = 100,
  });

  Future<GitCommitDetailResponse> fetchGitCommitDetail({
    required String address,
    required String projectPath,
    required String hash,
  });
}
