import 'package:muop_agent/features/api_docs/domain/openapi_models.dart';

/// Đặc tả OpenAPI 3.0.3 đầy đủ dự phòng khi máy chủ đích chưa cập nhật route `/api/openapi.json` (HTTP 404).
/// Khi máy chủ hỗ trợ `/api/openapi.json`, client luôn ưu tiên dữ liệu trực tiếp từ máy chủ.
class OpenApiFallbackSpec {
  const OpenApiFallbackSpec._();

  static OpenApiDocument build(String baseUrl) {
    final paths = <String, dynamic>{};

    void addOp(
      String path,
      String method,
      String tag,
      String opId,
      String summary, {
      String description = '',
      List<(String name, String loc, bool req, String type, String desc)>
          params =
          const [],
      String? reqSchemaRef,
      Map<String, dynamic>? bodyExample,
      String? respSchemaRef,
      bool binaryResp = false,
    }) {
      (paths[path] ??= <String, dynamic>{})[method] = <String, dynamic>{
        'tags': [tag],
        'operationId': opId,
        'summary': summary,
        if (description.isNotEmpty) 'description': description,
        if (params.isNotEmpty)
          'parameters': [
            for (final p in params)
              {
                'name': p.$1,
                'in': p.$2,
                'required': p.$3,
                'description': p.$5,
                'schema': {'type': p.$4},
              },
          ],
        if (bodyExample != null || reqSchemaRef != null)
          'requestBody': {
            'required': true,
            'content': {
              'application/json': {
                'schema': reqSchemaRef != null
                    ? {r'$ref': '#/components/schemas/$reqSchemaRef'}
                    : {'type': 'object'},
                'example': ?bodyExample,
              },
            },
          },
        'responses': {
          '200': binaryResp
              ? {
                  'description': 'Dữ liệu nhị phân / luồng',
                  'content': {
                    'application/octet-stream': {
                      'schema': {'type': 'string', 'format': 'binary'},
                    },
                  },
                }
              : {
                  'description': 'Thành công',
                  'content': {
                    'application/json': {
                      'schema': respSchemaRef != null
                          ? {r'$ref': '#/components/schemas/$respSchemaRef'}
                          : {'type': 'object'},
                    },
                  },
                },
        },
      };
    }

    // --- 1. Meta & Health ---
    addOp(
      '/ping',
      'get',
      'Meta & Health',
      'pingRoot',
      'Kiểm tra máy chủ hoạt động',
    );
    addOp(
      '/health',
      'get',
      'Meta & Health',
      'healthCheck',
      'Kiểm tra sức khỏe máy chủ',
    );
    addOp(
      '/api/ping',
      'get',
      'Meta & Health',
      'apiPing',
      'Kiểm tra máy chủ (/api/ping)',
    );
    addOp(
      '/api/openapi.json',
      'get',
      'Meta & Health',
      'getOpenApiSpec',
      'Tải đặc tả OpenAPI 3.0.3 (JSON)',
    );
    addOp(
      '/api/meta',
      'get',
      'Meta & Health',
      'getMeta',
      'Lấy projects, models, hostname, LAN IPs',
    );
    addOp(
      '/api/streams',
      'get',
      'Meta & Health',
      'getActiveStreams',
      'Danh sách các lượt chat đang chạy',
    );
    addOp(
      '/api/quota',
      'get',
      'Meta & Health',
      'getQuotaAll',
      'Lấy quota agy và claude',
    );
    addOp(
      '/api/quota/agy',
      'get',
      'Meta & Health',
      'getQuotaAgy',
      'Lấy quota Antigravity (agy)',
    );
    addOp(
      '/api/quota/claude',
      'get',
      'Meta & Health',
      'getQuotaClaude',
      'Lấy quota Claude Code',
    );

    // --- 2. Sessions & History ---
    addOp(
      '/api/sessions',
      'get',
      'Sessions & History',
      'listSessions',
      'Danh sách tóm tắt các conversation',
    );
    addOp(
      '/api/session',
      'get',
      'Sessions & History',
      'getSession',
      'Chi tiết conversation (tối đa 100 steps gần nhất)',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/session/detail',
      'get',
      'Sessions & History',
      'getSessionDetail',
      'Chi tiết conversation (alias)',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/conversation/sync',
      'get',
      'Sessions & History',
      'getConversationSync',
      'Đồng bộ trang cuối hoặc delta của room hội thoại theo syncId',
      params: [
        (
          'syncId',
          'query',
          true,
          'string',
          'Mã phiên đồng bộ do ACK conversation:watch trả về',
        ),
        ('pageToken', 'query', false, 'string', 'Con trỏ trang tiếp theo'),
      ],
    );
    addOp(
      '/api/session/steps',
      'get',
      'Sessions & History',
      'getSessionSteps',
      'Phân trang lịch sử các bước cũ hơn',
      params: [
        ('id', 'query', true, 'string', 'ID conversation'),
        ('before_step', 'query', false, 'integer', 'Bước mốc'),
        ('limit', 'query', false, 'integer', 'Số bước mỗi trang'),
      ],
    );
    addOp(
      '/api/session/share',
      'get',
      'Sessions & History',
      'getSessionShare',
      'Đọc lịch sử chia sẻ tiến tới theo trang',
      params: [
        ('id', 'query', true, 'string', 'ID conversation'),
        ('from_step', 'query', false, 'integer', 'Step bắt đầu'),
        ('page', 'query', false, 'integer', 'Trang (từ 0)'),
        ('limit', 'query', false, 'integer', 'Kích thước trang (max 100)'),
      ],
    );
    addOp(
      '/api/conversation/model',
      'get',
      'Sessions & History',
      'getConversationModel',
      'Lấy model đã lưu của conversation',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/conversation/model',
      'post',
      'Sessions & History',
      'setConversationModel',
      'Lưu model cho conversation',
      bodyExample: {
        'conversationId': 'conv-123',
        'model': 'claude-cli:claude-sonnet-4-5',
      },
    );
    addOp(
      '/api/model/context-limit',
      'post',
      'Sessions & History',
      'setModelContextLimit',
      'Đặt giới hạn context thủ công cho model',
      bodyExample: {'model': 'claude-cli:claude-sonnet-4-5', 'limit': 1000000},
    );

    // --- 3. Chat & Scheduling ---
    addOp(
      '/api/chat/send',
      'post',
      'Chat & Scheduling',
      'chatSend',
      'Gửi prompt tới AI Agent (agy hoặc claude-cli)',
      reqSchemaRef: 'ChatSendRequest',
      respSchemaRef: 'ChatSendResponse',
      bodyExample: {
        'prompt': 'Kiểm tra trạng thái dự án',
        'projectPath': '/path/to/project',
        'conversationId': '',
        'agentName': 'Coordinator',
        'model': 'claude-cli:claude-sonnet-4-5',
        'clientMessageId': 'cm-123',
        'images': <dynamic>[],
      },
    );
    addOp(
      '/api/chat/handoff',
      'post',
      'Chat & Scheduling',
      'chatHandoff',
      'Bàn giao lượt chat sang provider khác cùng hội thoại gốc',
      reqSchemaRef: 'ChatSendRequest',
      respSchemaRef: 'ChatSendResponse',
      bodyExample: {
        'conversationId': 'conv-123',
        'prompt': 'Tiếp tục với provider khác',
        'projectPath': '/path/to/project',
        'model': 'agy:gemini-2.5-pro',
        'agentName': 'Coordinator',
        'clientMessageId': 'cm-124',
        'images': <dynamic>[],
      },
    );
    addOp(
      '/api/chat/message-status',
      'get',
      'Chat & Scheduling',
      'getChatMessageStatus',
      'Tra cứu trạng thái gửi tin theo clientMessageId (accepted, pending, failed, unknown)',
      params: [
        ('clientMessageId', 'query', true, 'string', 'Mã tin nhắn phía client'),
      ],
      respSchemaRef: 'ChatSendResponse',
    );
    addOp(
      '/api/chat/plan/answer',
      'post',
      'Chat & Scheduling',
      'answerChatPlan',
      'Duyệt, góp ý hoặc hủy kế hoạch ExitPlanMode trong lượt Claude',
      bodyExample: {
        'conversationId': 'conv-123',
        'requestId': 'req-1',
        'decision': 'approve',
        'feedback': '',
      },
    );
    addOp(
      '/api/chat/stop',
      'post',
      'Chat & Scheduling',
      'chatStop',
      'Dừng khẩn cấp lượt chat đang chạy',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/chat/attachment',
      'get',
      'Chat & Scheduling',
      'getChatAttachment',
      'Tải ảnh đính kèm trong lịch sử chat',
      params: [
        ('path', 'query', false, 'string', 'Đường dẫn ảnh upload (agy)'),
        ('cid', 'query', false, 'string', 'Session ID (Claude hoặc Codex)'),
        ('codex', 'query', false, 'string', 'Khóa ảnh trong rollout Codex'),
        ('uuid', 'query', false, 'string', 'UUID bước user (Claude)'),
        ('i', 'query', false, 'integer', 'Chỉ số ảnh'),
      ],
      binaryResp: true,
    );
    addOp(
      '/api/chat/permission',
      'post',
      'Chat & Scheduling',
      'answerChatPermission',
      'Trả lời yêu cầu cấp quyền dùng tool (Claude)',
      bodyExample: {
        'conversationId': 'conv-123',
        'requestId': 'req-1',
        'behavior': 'allow',
        'message': '',
      },
    );
    addOp(
      '/api/settings/permission',
      'get',
      'Chat & Scheduling',
      'getPermissionMode',
      'Xem chế độ quyền hiện tại của provider',
      params: [('provider', 'query', true, 'string', 'claude hoặc agy')],
    );
    addOp(
      '/api/settings/permission',
      'post',
      'Chat & Scheduling',
      'setPermissionMode',
      'Đổi chế độ quyền cho provider (claude)',
      bodyExample: {'provider': 'claude', 'mode': 'ask'},
    );
    addOp(
      '/api/chat/schedule',
      'post',
      'Chat & Scheduling',
      'scheduleChatSend',
      'Hẹn giờ gửi tin nhắn (1..604800 giây)',
      bodyExample: {
        'conversationId': 'conv-123',
        'projectPath': '/path/to/project',
        'model': 'claude-cli:claude-sonnet-4-5',
        'agentName': 'Coordinator',
        'prompt': 'Tiếp tục kiểm tra',
        'delaySeconds': 300,
      },
    );
    addOp(
      '/api/chat/schedule/cancel',
      'post',
      'Chat & Scheduling',
      'cancelScheduledSend',
      'Hủy lịch hẹn gửi tin',
      bodyExample: {'id': 'sched-1'},
    );
    addOp(
      '/api/chat/retry/confirm',
      'post',
      'Chat & Scheduling',
      'confirmRetry',
      'Xác nhận hẹn gửi lại lượt bị rate-limit',
      bodyExample: {'conversationId': 'conv-123', 'autoRetry': false},
    );
    addOp(
      '/api/chat/retry/dismiss',
      'post',
      'Chat & Scheduling',
      'dismissRetry',
      'Bỏ qua quyết định retry đang chờ',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/chat/retry/cancel',
      'post',
      'Chat & Scheduling',
      'cancelRetry',
      'Hủy lịch tự gửi lại đang đếm ngược',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/chat/retry/send-now',
      'post',
      'Chat & Scheduling',
      'retrySendNow',
      'Gửi ngay lịch retry không đợi hết giờ',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/chat/retry/config',
      'get',
      'Chat & Scheduling',
      'getRetryConfig',
      'Đọc cấu hình tự gửi lại',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/chat/retry/config',
      'post',
      'Chat & Scheduling',
      'saveRetryConfig',
      'Lưu cấu hình tự gửi lại',
      bodyExample: {
        'conversationId': 'conv-123',
        'enabled': true,
        'prompt': '',
        'maxAttempts': 8,
        'intervalMinutes': 5,
        'useQuotaReset': true,
      },
    );
    addOp(
      '/api/chat/retry/state',
      'get',
      'Chat & Scheduling',
      'getRetryState',
      'Đọc trạng thái retry và hẹn giờ hiện tại',
      params: [('id', 'query', false, 'string', 'ID conversation')],
    );

    // --- 4. Projects & Trash ---
    addOp(
      '/api/project/create',
      'post',
      'Projects & Trash',
      'createProject',
      'Tạo project mới trong workspace',
      bodyExample: {
        'name': 'new-project',
        'template': 'standard',
        'description': '',
      },
    );
    addOp(
      '/api/project/delete',
      'post',
      'Projects & Trash',
      'deleteProject',
      'Ẩn project (đưa vào Thùng rác)',
      bodyExample: {'name': 'my-project'},
    );
    addOp(
      '/api/conversation/delete',
      'post',
      'Projects & Trash',
      'deleteConversation',
      'Ẩn conversation (đưa vào Thùng rác)',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/conversation/clean',
      'post',
      'Projects & Trash',
      'cleanOldConversations',
      'Dọn conversation quá 1 tháng không tương tác, không ghim vào Thùng rác',
      bodyExample: {'olderThanDays': 30, 'dryRun': false},
    );
    addOp(
      '/api/project/agents',
      'get',
      'Projects & Trash',
      'getProjectAgents',
      'Danh sách agents, skills và rules của project',
      params: [
        ('path', 'query', false, 'string', 'Đường dẫn project'),
        ('name', 'query', false, 'string', 'Tên project'),
      ],
    );
    addOp(
      '/api/claude/extensions',
      'get',
      'Projects & Trash',
      'getClaudeExtensions',
      'Danh sách skill/agent/command Claude Code',
      params: [('path', 'query', false, 'string', 'Đường dẫn project')],
    );
    addOp(
      '/api/mcp/tools',
      'get',
      'Projects & Trash',
      'listMcpTools',
      'Danh mục MCP tools',
    );
    addOp(
      '/api/trash',
      'get',
      'Projects & Trash',
      'listTrash',
      'Danh sách item trong Thùng rác',
    );
    addOp(
      '/api/trash/restore',
      'post',
      'Projects & Trash',
      'restoreTrashItem',
      'Khôi phục item từ Thùng rác',
      bodyExample: {'kind': 'conversation', 'id': 'conv-123'},
    );
    addOp(
      '/api/trash/purge',
      'post',
      'Projects & Trash',
      'purgeTrashItem',
      'Xóa vĩnh viễn item khỏi máy chủ',
      bodyExample: {'kind': 'conversation', 'id': 'conv-123'},
    );
    addOp(
      '/api/trash/purge-all',
      'post',
      'Projects & Trash',
      'purgeAllTrash',
      'Xóa vĩnh viễn mọi item trong Thùng rác',
    );

    // --- 5. Git ---
    addOp(
      '/api/git/history',
      'get',
      'Git',
      'getGitHistory',
      'Lịch sử commit Git',
      params: [
        ('projectPath', 'query', true, 'string', 'Đường dẫn project'),
        ('branch', 'query', false, 'string', 'Tên nhánh'),
        ('limit', 'query', false, 'integer', 'Số commit tối đa'),
      ],
    );
    addOp(
      '/api/git/status',
      'get',
      'Git',
      'getGitStatus',
      'Trạng thái file thay đổi so với HEAD',
      params: [('projectPath', 'query', true, 'string', 'Đường dẫn project')],
    );
    addOp(
      '/api/git/commit',
      'get',
      'Git',
      'getGitCommit',
      'Chi tiết một commit Git',
      params: [
        ('projectPath', 'query', true, 'string', 'Đường dẫn project'),
        ('hash', 'query', true, 'string', 'Commit hash (4-40 hex)'),
      ],
    );
    addOp(
      '/api/git/push',
      'post',
      'Git',
      'gitPush',
      'Đẩy commit lên remote (git push)',
      bodyExample: {'projectPath': '/path/to/project', 'branch': 'main'},
    );

    // --- 6. Plans & Interactions ---
    addOp(
      '/api/plan/pending',
      'get',
      'Plans & Interactions',
      'getPendingPlans',
      'Danh sách Plan artifact đang chờ duyệt',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/plan/action',
      'post',
      'Plans & Interactions',
      'performPlanAction',
      'Duyệt, từ chối hoặc hủy kế hoạch',
      bodyExample: {
        'conversationId': 'conv-123',
        'fileName': 'implementation_plan.md',
        'action': 'approve',
        'feedback': '',
        'model': 'agy:default',
      },
    );
    addOp(
      '/api/claude/pending',
      'get',
      'Plans & Interactions',
      'getClaudePending',
      'Lấy tương tác AskUserQuestion / ExitPlanMode đang chờ',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/claude/respond',
      'post',
      'Plans & Interactions',
      'respondClaudePending',
      'Trả lời câu hỏi hoặc duyệt kế hoạch Claude Code',
      bodyExample: {
        'conversationId': 'conv-123',
        'toolUseId': 'toolu_01',
        'decision': 'approve',
        'feedback': '',
        'answers': <dynamic>[],
      },
    );
    addOp(
      '/api/ai-questions',
      'get',
      'Plans & Interactions',
      'getAiQuestions',
      'Danh sách câu hỏi AI (agy)',
      params: [('conversationId', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/ai-questions/answer',
      'post',
      'Plans & Interactions',
      'answerAiQuestion',
      'Ghi câu trả lời cho câu hỏi AI (agy)',
      bodyExample: {'questionId': 'q-1', 'answer': 'Đồng ý'},
    );

    // --- 7. Files & FS Ops ---
    addOp(
      '/api/fs/stat',
      'get',
      'Files & FS Ops',
      'fsStat',
      'Metadata tệp/thư mục trong workspace',
      params: [('path', 'query', true, 'string', 'Đường dẫn tuyệt đối')],
    );
    addOp(
      '/api/fs/list',
      'get',
      'Files & FS Ops',
      'fsList',
      'Liệt kê thư mục trong workspace',
      params: [('path', 'query', true, 'string', 'Đường dẫn tuyệt đối')],
    );
    addOp(
      '/api/fs/read',
      'get',
      'Files & FS Ops',
      'fsRead',
      'Đọc tệp nhị phân theo offset/length',
      params: [
        ('path', 'query', true, 'string', 'Đường dẫn tệp'),
        ('offset', 'query', false, 'integer', 'Byte bắt đầu'),
        ('length', 'query', false, 'integer', 'Số byte đọc'),
      ],
      binaryResp: true,
    );
    addOp(
      '/api/fs/write',
      'put',
      'Files & FS Ops',
      'fsWrite',
      'Ghi nội dung tệp',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
    );
    addOp(
      '/api/fs/patch',
      'put',
      'Files & FS Ops',
      'fsPatch',
      'Ghi từng đoạn tệp (FUSE)',
      params: [
        ('path', 'query', true, 'string', 'Đường dẫn tệp'),
        ('truncate', 'query', false, 'integer', 'Kích thước cắt'),
      ],
    );
    addOp(
      '/api/fs/mkdir',
      'post',
      'Files & FS Ops',
      'fsMkdir',
      'Tạo thư mục mới',
      bodyExample: {'path': '/path/to/dir'},
    );
    addOp(
      '/api/fs/delete',
      'post',
      'Files & FS Ops',
      'fsDelete',
      'Xóa tệp hoặc thư mục',
      bodyExample: {'path': '/path/to/target', 'recursive': false},
    );
    addOp(
      '/api/fs/rename',
      'post',
      'Files & FS Ops',
      'fsRename',
      'Đổi tên hoặc di chuyển tệp/thư mục',
      bodyExample: {'from': '/path/a', 'to': '/path/b', 'overwrite': false},
    );
    addOp(
      '/api/files/list',
      'get',
      'Files & FS Ops',
      'filesList',
      'Liệt kê thư mục (legacy)',
      params: [
        ('path', 'query', false, 'string', 'Đường dẫn'),
        ('showHidden', 'query', false, 'boolean', 'Hiện tệp ẩn'),
      ],
    );
    addOp(
      '/api/files/read',
      'get',
      'Files & FS Ops',
      'filesRead',
      'Đọc tệp văn bản kèm gitDiff',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
    );
    addOp(
      '/api/files/lines',
      'get',
      'Files & FS Ops',
      'filesReadLines',
      'Đọc tệp văn bản theo dòng',
      params: [
        ('path', 'query', true, 'string', 'Đường dẫn tệp'),
        ('offset', 'query', false, 'integer', 'Dòng bắt đầu'),
        ('limit', 'query', false, 'integer', 'Số dòng'),
      ],
    );
    addOp(
      '/api/files/download',
      'get',
      'Files & FS Ops',
      'filesDownload',
      'Tải xuống tệp (nhị phân)',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
      binaryResp: true,
    );
    addOp(
      '/api/fsmount/ensure',
      'post',
      'Files & FS Ops',
      'fsmountEnsure',
      'Đảm bảo mount FUSE tới project máy khác',
      bodyExample: {
        'urls': ['http://192.168.1.10:8787'],
        'projectPath': '/path/to/proj',
        'originHost': 'host-a',
      },
    );
    addOp(
      '/api/fsmount/register',
      'post',
      'Files & FS Ops',
      'fsmountRegister',
      'Đăng ký thăm dò máy chính',
      bodyExample: {
        'urls': ['http://192.168.1.10:8787'],
        'projectPath': '/path/to/proj',
        'originHost': 'host-a',
      },
    );
    addOp(
      '/api/fsmount/list',
      'get',
      'Files & FS Ops',
      'fsmountList',
      'Danh sách điểm mount FUSE đang hoạt động',
    );
    addOp(
      '/api/fsmount/unmount',
      'post',
      'Files & FS Ops',
      'fsmountUnmount',
      'Gỡ một điểm mount FUSE',
      bodyExample: {'mountPoint': '/path/to/mount'},
    );

    // --- 8. LSP & Code ---
    addOp(
      '/api/lsp/settings',
      'get',
      'LSP & Code',
      'getLspSettings',
      'Trạng thái Language Server (Go, Dart, Rust)',
    );
    addOp(
      '/api/lsp/settings',
      'post',
      'LSP & Code',
      'setLspSettings',
      'Cấu hình đường dẫn Language Server',
      bodyExample: {'language': 'rust', 'path': '/usr/bin/rust-analyzer'},
    );
    addOp(
      '/api/code/fold',
      'get',
      'LSP & Code',
      'getCodeFold',
      'Vùng gấp code từ LSP',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
    );
    addOp(
      '/api/code/symbols',
      'get',
      'LSP & Code',
      'getCodeSymbols',
      'Danh sách ký hiệu/hàm trong tệp',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
    );
    addOp(
      '/api/code/tokens',
      'get',
      'LSP & Code',
      'getCodeTokens',
      'Semantic tokens của tệp',
      params: [('path', 'query', true, 'string', 'Đường dẫn tệp')],
    );
    addOp(
      '/api/code/definition',
      'post',
      'LSP & Code',
      'gotoCodeDefinition',
      'Nhảy tới định nghĩa (Go to Definition)',
      bodyExample: {'path': '/path/to/main.rs', 'line': 10, 'character': 5},
    );
    addOp(
      '/api/code/references',
      'post',
      'LSP & Code',
      'findCodeReferences',
      'Tìm tất cả tham chiếu',
      bodyExample: {'path': '/path/to/main.rs', 'line': 10, 'character': 5},
    );
    addOp(
      '/api/code/hover',
      'post',
      'LSP & Code',
      'getCodeHover',
      'Xem thông tin Hover từ LSP',
      bodyExample: {'path': '/path/to/main.rs', 'line': 10, 'character': 5},
    );

    // --- 9. SSH, SFTP & Processes ---
    addOp(
      '/api/ssh/hosts',
      'get',
      'SSH, SFTP & Processes',
      'listSshHosts',
      'Danh sách máy SSH đã lưu (gồm Máy này)',
    );
    addOp(
      '/api/ssh/sessions',
      'get',
      'SSH, SFTP & Processes',
      'listSshSessions',
      'Danh sách phiên terminal SSH đang mở',
    );
    addOp(
      '/api/ssh/hosts/save',
      'post',
      'SSH, SFTP & Processes',
      'saveSshHost',
      'Thêm hoặc sửa máy SSH',
      bodyExample: {
        'id': 0,
        'name': 'Prod Server',
        'host': '192.168.1.50',
        'port': 22,
        'username': 'ubuntu',
        'authType': 'key',
        'password': '',
        'privateKey': '',
      },
    );
    addOp(
      '/api/ssh/hosts/delete',
      'post',
      'SSH, SFTP & Processes',
      'deleteSshHost',
      'Xóa máy SSH theo id',
      bodyExample: {'id': 2},
    );
    addOp(
      '/api/ssh/exec',
      'post',
      'SSH, SFTP & Processes',
      'execSshCommand',
      'Thực thi lệnh shell qua SSH (hoặc trực tiếp trên Máy này)',
      description: 'Chạy lệnh một lần trên hostId (lấy từ GET /api/ssh/hosts). Hỗ trợ timeoutSecs, password (khi needsPassword: true) và savePassword.',
      reqSchemaRef: 'SshExecRequest',
      respSchemaRef: 'SshExecResponse',
      bodyExample: {
        'hostId': 1,
        'command': 'uname -a',
        'timeoutSecs': 30,
        'password': '',
        'savePassword': false,
      },
    );
    addOp(
      '/api/processes',
      'get',
      'SSH, SFTP & Processes',
      'getProcessesSnapshot',
      'Danh sách tiến trình CPU/RAM của máy',
      params: [('hostId', 'query', false, 'integer', 'ID máy SSH')],
    );
    addOp(
      '/api/processes/kill',
      'post',
      'SSH, SFTP & Processes',
      'killProcess',
      'Dừng tiến trình (TERM/KILL)',
      bodyExample: {'hostId': 1, 'pid': 12345, 'force': false},
    );
    addOp(
      '/api/sftp/open',
      'post',
      'SSH, SFTP & Processes',
      'sftpOpen',
      'Mở phiên SFTP tới máy SSH',
      bodyExample: {'hostId': 2},
    );
    addOp(
      '/api/sftp/local',
      'post',
      'SSH, SFTP & Processes',
      'sftpOpenLocal',
      'Mở phiên duyệt tệp trên Máy này',
    );
    addOp(
      '/api/sftp/close',
      'post',
      'SSH, SFTP & Processes',
      'sftpClose',
      'Đóng phiên SFTP',
      bodyExample: {'sessionId': 'sftp-1'},
    );
    addOp(
      '/api/sftp/list',
      'post',
      'SSH, SFTP & Processes',
      'sftpList',
      'Liệt kê thư mục qua SFTP',
      bodyExample: {'sessionId': 'sftp-1', 'path': '/home/user'},
    );
    addOp(
      '/api/sftp/op',
      'post',
      'SSH, SFTP & Processes',
      'sftpOp',
      'Thao tác mkdir / delete / rename qua SFTP',
      bodyExample: {
        'sessionId': 'sftp-1',
        'op': 'mkdir',
        'path': '/home/user/dir',
      },
    );
    addOp(
      '/api/sftp/upload',
      'post',
      'SSH, SFTP & Processes',
      'sftpUpload',
      'Tải tệp lên máy qua SFTP',
      bodyExample: {
        'sessionId': 'sftp-1',
        'path': '/tmp/a.txt',
        'dataBase64': 'aGVsbG8=',
      },
    );
    addOp(
      '/api/sftp/read',
      'post',
      'SSH, SFTP & Processes',
      'sftpRead',
      'Đọc nội dung tệp văn bản qua SFTP',
      bodyExample: {'sessionId': 'sftp-1', 'path': '/tmp/a.txt'},
    );
    addOp(
      '/api/sftp/download/prepare',
      'post',
      'SSH, SFTP & Processes',
      'sftpPrepareDownload',
      'Chuẩn bị tải xuống qua SFTP',
      bodyExample: {'sessionId': 'sftp-1', 'path': '/tmp/a.bin'},
    );
    addOp(
      '/api/sftp/download/{id}',
      'get',
      'SSH, SFTP & Processes',
      'sftpDownloadGet',
      'Tải luồng tệp SFTP theo id',
      params: [('id', 'path', true, 'string', 'ID tải xuống')],
      binaryResp: true,
    );

    // --- 10. Docker & Screen ---
    addOp(
      '/api/docker/sessions',
      'get',
      'Docker & Screen',
      'listDockerSessions',
      'Danh sách phiên Docker',
    );
    addOp(
      '/api/docker/sessions/open',
      'post',
      'Docker & Screen',
      'openDockerSession',
      'Mở phiên Docker cho máy SSH',
      bodyExample: {'hostId': 1},
    );
    addOp(
      '/api/docker/sessions/scan',
      'post',
      'Docker & Screen',
      'scanDockerSession',
      'Quét lại container đang chạy',
      bodyExample: {'sessionId': 'docker-1'},
    );
    addOp(
      '/api/docker/sessions/action',
      'post',
      'Docker & Screen',
      'actionDockerContainers',
      'Stop hoặc restart container',
      bodyExample: {
        'sessionId': 'docker-1',
        'action': 'restart',
        'containerIds': ['a1b2c3d4e5f6'],
      },
    );
    addOp(
      '/api/docker/sessions/close',
      'post',
      'Docker & Screen',
      'closeDockerSession',
      'Đóng phiên Docker',
      bodyExample: {'sessionId': 'docker-1'},
    );
    addOp(
      '/api/screen/status',
      'get',
      'Docker & Screen',
      'getScreenStatus',
      'Trạng thái chia sẻ màn hình',
    );
    addOp(
      '/api/screen/toggle',
      'post',
      'Docker & Screen',
      'toggleScreenStream',
      'Bật/tắt chia sẻ màn hình',
    );
    addOp(
      '/api/screen/enable-control',
      'post',
      'Docker & Screen',
      'enableScreenControl',
      'Bật điều khiển chuột/phím từ xa',
    );
    addOp(
      '/api/screen/frame',
      'get',
      'Docker & Screen',
      'getScreenFrame',
      'Long-poll lấy khung JPEG mới nhất',
      params: [
        ('after', 'query', false, 'integer', 'Seq trước đó'),
        ('wait', 'query', false, 'integer', 'Chờ ms'),
      ],
      binaryResp: true,
    );
    addOp(
      '/api/screen/stream',
      'get',
      'Docker & Screen',
      'getScreenMjpegStream',
      'Luồng MJPEG liên tục',
      binaryResp: true,
    );
    addOp(
      '/api/screen/tiles',
      'get',
      'Docker & Screen',
      'getScreenTiles',
      'Tile vùng thay đổi màn hình',
    );
    addOp(
      '/api/server/restart',
      'post',
      'Docker & Screen',
      'restartServer',
      'Khởi động lại muop-agent-server',
    );
    addOp(
      '/api/server/shutdown',
      'post',
      'Docker & Screen',
      'shutdownServer',
      'Tắt muop-agent-server',
    );

    // --- 11. Auth & Setup ---
    addOp(
      '/api/agy/auth/status',
      'get',
      'Auth & Setup',
      'getAgyAuthStatus',
      'Trạng thái đăng nhập agy',
    );
    addOp(
      '/api/agy/auth/check',
      'post',
      'Auth & Setup',
      'checkAgyAuth',
      'Kiểm tra phiên đăng nhập agy',
    );
    addOp(
      '/api/agy/auth/logout',
      'post',
      'Auth & Setup',
      'logoutAgy',
      'Đăng xuất tài khoản agy',
    );
    addOp(
      '/api/agy/auth/login/start',
      'post',
      'Auth & Setup',
      'startAgyLogin',
      'Bắt đầu đăng nhập agy',
    );
    addOp(
      '/api/agy/auth/login/submit',
      'post',
      'Auth & Setup',
      'submitAgyLoginCode',
      'Gửi mã xác thực agy',
      bodyExample: {'code': '4/0A...'},
    );
    addOp(
      '/api/agy/auth/login/cancel',
      'post',
      'Auth & Setup',
      'cancelAgyLogin',
      'Hủy đăng nhập agy',
    );
    addOp(
      '/api/agy/verification/recheck',
      'post',
      'Auth & Setup',
      'recheckAgyVerification',
      'Kiểm tra lại xác minh agy',
    );
    addOp(
      '/api/claude/auth/status',
      'get',
      'Auth & Setup',
      'getClaudeAuthStatus',
      'Trạng thái đăng nhập Claude Code',
    );
    addOp(
      '/api/claude/auth/logout',
      'post',
      'Auth & Setup',
      'logoutClaude',
      'Đăng xuất Claude Code',
    );
    addOp(
      '/api/claude/auth/login/start',
      'post',
      'Auth & Setup',
      'startClaudeLogin',
      'Bắt đầu đăng nhập Claude Code',
    );
    addOp(
      '/api/claude/auth/login/submit',
      'post',
      'Auth & Setup',
      'submitClaudeLoginCode',
      'Gửi mã xác thực Claude',
      bodyExample: {'code': 'code#state'},
    );
    addOp(
      '/api/claude/auth/login/cancel',
      'post',
      'Auth & Setup',
      'cancelClaudeLogin',
      'Hủy đăng nhập Claude Code',
    );
    addOp(
      '/api/setup/status',
      'get',
      'Auth & Setup',
      'getSetupStatus',
      'Trạng thái cài đặt công cụ & workspace',
    );
    addOp(
      '/api/setup/install',
      'post',
      'Auth & Setup',
      'installSetupTool',
      'Cài đặt CLI agy hoặc claude',
      bodyExample: {'tool': 'claude'},
    );
    addOp(
      '/api/setup/select',
      'post',
      'Auth & Setup',
      'selectSetupClis',
      'Lưu danh sách CLI đã chọn',
      bodyExample: {
        'clis': ['agy', 'claude'],
      },
    );
    addOp(
      '/api/setup/workspace',
      'post',
      'Auth & Setup',
      'setSetupWorkspace',
      'Đặt thư mục gốc workspace',
      bodyExample: {'path': '/path/to/workspace'},
    );
    addOp(
      '/api/setup/tool-path',
      'post',
      'Auth & Setup',
      'setSetupToolPath',
      'Đặt đường dẫn binary thủ công',
      bodyExample: {'tool': 'agy', 'path': '/home/john/.local/bin/agy'},
    );
    addOp(
      '/api/setup/complete',
      'post',
      'Auth & Setup',
      'completeSetup',
      'Đánh dấu hoàn tất wizard',
    );
    addOp(
      '/api/verify/start',
      'post',
      'Auth & Setup',
      'startVerifyJob',
      'Chạy job kiểm tra dự án (MCP verify)',
      bodyExample: {'projectPath': '/path/to/project'},
    );
    addOp(
      '/api/verify/status',
      'get',
      'Auth & Setup',
      'getVerifyJobStatus',
      'Trạng thái job verify',
      params: [('id', 'query', true, 'string', 'ID job')],
    );
    addOp(
      '/api/verify/cancel',
      'post',
      'Auth & Setup',
      'cancelVerifyJob',
      'Hủy job verify',
      bodyExample: {'id': 'verify-1'},
    );

    // --- 12. Bridge ---
    addOp(
      '/api/bridge/status',
      'get',
      'Bridge',
      'getBridgeStatus',
      'Trạng thái cầu nối tới máy A',
    );
    addOp(
      '/api/bridge/peer',
      'post',
      'Bridge',
      'setBridgePeer',
      'Đặt hoặc ngắt địa chỉ máy A',
      bodyExample: {'url': 'http://192.168.1.10:8787'},
    );
    addOp(
      '/api/bridge/send',
      'post',
      'Bridge',
      'bridgeSend',
      'Gửi prompt tới máy A qua cầu nối',
      bodyExample: {
        'prompt': 'Chạy kiểm tra',
        'projectPath': '/path/to/project',
        'conversationId': '',
        'agentName': 'Coordinator',
        'model': 'claude-cli:claude-sonnet-4-5',
      },
    );
    addOp(
      '/api/bridge/continue',
      'post',
      'Bridge',
      'bridgeContinue',
      'Chuyển tiếp conversation sang máy A',
      bodyExample: {
        'conversationId': 'conv-local',
        'prompt': 'Làm tiếp bước 2',
        'projectPath': '/path/to/project',
        'model': 'claude-cli:claude-sonnet-4-5',
      },
    );
    addOp(
      '/api/bridge/stop',
      'post',
      'Bridge',
      'bridgeStop',
      'Dừng lượt chạy trên máy A',
      bodyExample: {'conversationId': 'conv-123'},
    );
    addOp(
      '/api/bridge/respond',
      'post',
      'Bridge',
      'bridgeRespond',
      'Proxy trả lời tương tác Claude trên máy A',
      bodyExample: {
        'conversationId': 'conv-123',
        'toolUseId': 'toolu_01',
        'decision': 'approve',
      },
    );
    addOp(
      '/api/bridge/pending',
      'get',
      'Bridge',
      'bridgePending',
      'Proxy lấy tương tác chờ của máy A',
      params: [('conversationId', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/bridge/meta',
      'get',
      'Bridge',
      'bridgeMeta',
      'Proxy metadata model từ máy A',
    );
    addOp(
      '/api/bridge/quota',
      'get',
      'Bridge',
      'bridgeQuota',
      'Proxy quota từ máy A',
      params: [('provider', 'query', true, 'string', 'agy hoặc claude')],
    );
    addOp(
      '/api/bridge/sessions',
      'get',
      'Bridge',
      'bridgeSessions',
      'Proxy danh sách conversation trên máy A',
    );
    addOp(
      '/api/bridge/session',
      'get',
      'Bridge',
      'bridgeSession',
      'Proxy chi tiết conversation từ máy A',
      params: [('id', 'query', true, 'string', 'ID conversation')],
    );
    addOp(
      '/api/bridge/attachment',
      'get',
      'Bridge',
      'bridgeAttachment',
      'Proxy ảnh đính kèm của máy A',
      params: [
        ('path', 'query', false, 'string', 'Đường dẫn ảnh'),
        ('cid', 'query', false, 'string', 'Session ID (Claude hoặc Codex)'),
        ('uuid', 'query', false, 'string', 'UUID bước user (Claude)'),
        ('codex', 'query', false, 'string', 'Khóa ảnh trong rollout Codex'),
        ('i', 'query', false, 'integer', 'Chỉ số ảnh'),
      ],
      binaryResp: true,
    );
    addOp(
      '/api/bridge/fsmount',
      'get',
      'Bridge',
      'bridgeFsmountList',
      'Danh sách mount FUSE trên máy A',
    );
    addOp(
      '/api/bridge/fsmount/mount',
      'post',
      'Bridge',
      'bridgeFsmountMount',
      'Mount workspace về máy A',
      bodyExample: {
        'urls': ['http://192.168.1.20:8787'],
        'projectPath': '/path/to/proj',
        'originHost': 'host-b',
      },
    );
    addOp(
      '/api/bridge/fsmount/unmount',
      'post',
      'Bridge',
      'bridgeFsmountUnmount',
      'Gỡ mount trên máy A',
      bodyExample: {'mountPoint': '/path/to/mount'},
    );

    final json = <String, dynamic>{
      'openapi': '3.0.3',
      'info': {
        'title': 'Mướp Agent Server API',
        'version': '1.0.0',
        'description': 'REST API (JSON camelCase, tối đa 64MB) và Socket.IO v4 realtime của Mướp Agent Monitor.',
      },
      'servers': [
        {'url': baseUrl, 'description': 'Active Server'},
      ],
      'tags': [
        {
          'name': 'Meta & Health',
          'description': 'Kiểm tra kết nối, metadata và quota',
        },
        {
          'name': 'Sessions & History',
          'description': 'Hội thoại và phân trang lịch sử',
        },
        {
          'name': 'Chat & Scheduling',
          'description': 'Gửi/dừng chat, hẹn giờ và tự gửi lại',
        },
        {
          'name': 'Projects & Trash',
          'description': 'Project, MCP tools và Thùng rác',
        },
        {'name': 'Git', 'description': 'Lịch sử, trạng thái và push Git'},
        {
          'name': 'Plans & Interactions',
          'description': 'Duyệt kế hoạch và hỏi đáp',
        },
        {
          'name': 'Files & FS Ops',
          'description': 'Đọc/ghi tệp trong workspace và FUSE mount',
        },
        {
          'name': 'LSP & Code',
          'description': 'Go to definition, references, hover, symbols',
        },
        {
          'name': 'SSH, SFTP & Processes',
          'description': 'Quản lý máy SSH, thực thi lệnh, SFTP và tiến trình',
        },
        {
          'name': 'Docker & Screen',
          'description': 'Container Docker và luồng màn hình',
        },
        {
          'name': 'Auth & Setup',
          'description': 'Đăng nhập agy/Claude, wizard và verify',
        },
        {'name': 'Bridge', 'description': 'Cầu nối điều khiển máy khác'},
      ],
      'paths': paths,
      'components': {
        'schemas': {
          'ChatSendRequest': {
            'type': 'object',
            'required': ['prompt'],
            'properties': {
              'prompt': {'type': 'string'},
              'projectPath': {'type': 'string'},
              'conversationId': {'type': 'string'},
              'agentName': {'type': 'string'},
              'model': {'type': 'string'},
              'clientMessageId': {'type': 'string'},
              'images': {
                'type': 'array',
                'items': {'type': 'object'},
              },
            },
          },
          'ChatSendResponse': {
            'type': 'object',
            'properties': {
              'ok': {'type': 'boolean'},
              'status': {
                'type': 'string',
                'enum': ['accepted', 'pending', 'failed', 'unknown'],
              },
              'clientMessageId': {'type': 'string'},
              'conversationId': {'type': 'string'},
              'rootId': {'type': 'string'},
              'projectPath': {'type': 'string'},
              'source': {'type': 'string'},
              'delivery': {'type': 'string'},
              'error': {'type': 'string'},
            },
          },
          'SshExecRequest': {
            'type': 'object',
            'required': ['hostId', 'command'],
            'properties': {
              'hostId': {'type': 'integer'},
              'command': {'type': 'string'},
              'timeoutSecs': {'type': 'integer'},
              'password': {'type': 'string'},
              'savePassword': {'type': 'boolean'},
            },
          },
          'SshExecResponse': {
            'type': 'object',
            'properties': {
              'ok': {'type': 'boolean'},
              'exitCode': {'type': 'integer'},
              'stdout': {'type': 'string'},
              'stderr': {'type': 'string'},
              'error': {'type': 'string'},
              'needsPassword': {'type': 'boolean'},
              'passwordKind': {'type': 'string'},
            },
          },
        },
      },
      'x-socketio-events': {
        'clientToServer': [
          {
            'event': 'request-sessions',
            'payload': 'null',
            'ack': 'Phát sessions:list',
          },
          {
            'event': 'request-meta',
            'payload': 'null',
            'ack': 'Phát meta:update',
          },
          {
            'event': 'conversation:watch',
            'payload': '{ conversationId, viewId, cursor? }',
            'ack':
                '{ ok, rootId, viewId, mode, throughCursor, syncId, error? }',
          },
          {
            'event': 'conversation:head',
            'payload': '{ conversationId, rootId, viewId? }',
            'ack': '{ ok, rootId, throughCursor, error? }',
          },
          {
            'event': 'conversation:unwatch',
            'payload': '{ viewId, conversationId }',
            'ack': '{ ok, viewId }',
          },
          {
            'event': 'chat:send',
            'payload': 'ChatSendRequest',
            'ack': 'ChatSendResponse',
          },
          {
            'event': 'chat:stop',
            'payload': '{ conversationId }',
            'ack': '{ ok, stopped }',
          },
          {
            'event': 'ssh:open',
            'payload': '{ hostId, cols, rows }',
            'ack': '{ ok, sessionId, error }',
          },
          {
            'event': 'ssh:attach',
            'payload': '{ sessionId }',
            'ack': '{ ok, sessionId, hostName, buffer }',
          },
        ],
        'serverToClient': [
          {
            'event': 'sessions:list',
            'payload': '{ sessions: [SessionSummary] }',
            'when': 'Sau request-sessions',
          },
          {
            'event': 'session:summary',
            'payload': 'SessionSummary',
            'when': 'Tóm tắt hội thoại trên sidebar thay đổi',
          },
          {
            'event': 'session:removed',
            'payload': '{ id }',
            'when': 'Hội thoại bị xóa/ẩn',
          },
          {
            'event': 'conversation:update',
            'payload': '{ rootId, fromCursor, toCursor, upserts, removedStepIds, session? }',
            'when':
                'Phát vào room conversation:{rootId} khi hội thoại thay đổi',
          },
          {
            'event': 'conversation:stream',
            'payload': '{ rootId, turnId, streamSeq, stream }',
            'when': 'Phát vào room conversation:{rootId} khi lượt đang stream',
          },
          {
            'event': 'ssh:data',
            'payload': '{ sessionId, data }',
            'when': 'Đầu ra terminal SSH',
          },
        ],
      },
    };
    return OpenApiDocument.fromJson(json);
  }
}
