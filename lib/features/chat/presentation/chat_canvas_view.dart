import 'dart:async';
import 'dart:math' as math;

import 'package:cross_file/cross_file.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/rendering.dart' show RenderProxyBox, ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_verification_banner.dart';
import 'package:muop_agent/features/asr/data/platform_voice_recorder.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';
import 'package:muop_agent/features/asr/domain/voice_recorder.dart';
import 'package:muop_agent/features/asr/presentation/voice_composer_controller.dart';
import 'package:muop_agent/features/asr/presentation/voice_composer_widgets.dart';
import 'package:muop_agent/features/agent_map/domain/turn_lanes.dart';
import 'package:muop_agent/features/chat/domain/ask_questions.dart';
import 'package:muop_agent/features/chat/domain/turn_pm_touch.dart';
import 'package:muop_agent/features/chat/presentation/mcp_tool_groups_section.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/chat/domain/checklist_steps.dart';
import 'package:muop_agent/core/theme/chat_theme_painter.dart';
import 'package:muop_agent/features/agy_auth/data/agy_sandbox_repository.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';
import 'package:muop_agent/core/widgets/chat_chip.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/app_markdown_view.dart';
import 'package:muop_agent/core/widgets/spinning_icon.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/core/widgets/token_pair_chips.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/chat/domain/turn_duration.dart';
import 'package:muop_agent/features/chat/presentation/composer_attachment_drop.dart';
import 'package:muop_agent/features/chat/presentation/composer_clipboard_image.dart';
import 'package:muop_agent/features/chat/presentation/composer_image_picker.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';
import 'package:muop_agent/features/chat/presentation/permission_request_card.dart';
import 'package:muop_agent/features/chat/presentation/plan_permission_card.dart';
import 'package:muop_agent/features/chat/presentation/permission_mode_chip.dart';
import 'package:muop_agent/features/delegation/presentation/pm_mode_chip.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/chat/presentation/run_command_dialog.dart';
import 'package:muop_agent/features/chat/presentation/text_tail.dart';
import 'package:muop_agent/features/chat/presentation/turn_action_presenter.dart';
import 'package:muop_agent/features/chat/presentation/turn_actions_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/interactions/presentation/interaction_dialogs.dart';
import 'package:muop_agent/features/interactions/presentation/interaction_widgets.dart';
import 'package:muop_agent/features/interactions/presentation/rate_retry_widgets.dart';
import 'package:muop_agent/features/interactions/presentation/retry_decision_card.dart';
import 'package:muop_agent/features/interactions/presentation/retry_config_sheet.dart';
import 'package:muop_agent/features/interactions/presentation/schedule_send_sheet.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/presentation/downloaded_file_action.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';
import 'package:muop_agent/features/subagents/presentation/agent_step_detail_sheet.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_sheet.dart';

part 'canvas/ask_question_card.dart';
part 'canvas/blocks.dart';
part 'canvas/canvas_models.dart';
part 'canvas/chat_wallpaper.dart';
part 'canvas/checklist_card.dart';
part 'canvas/composer.dart';
part 'canvas/dialogs.dart';
part 'canvas/dock.dart';
part 'canvas/files_changed_card.dart';
part 'canvas/model_bar.dart';
part 'canvas/pm_plans.dart';
part 'canvas/running_modals.dart';
part 'canvas/scroll.dart';
part 'canvas/task_panel.dart';
part 'canvas/thinking_widgets.dart';
part 'canvas/turns.dart';
part 'canvas/welcome.dart';

class ChatCanvasView extends StatefulWidget {
  const ChatCanvasView({
    super.key,
    this.outgoingMessages = const [],
    this.onRetryOutgoing,
    this.onCancelOutgoing,
    this.outgoingStatusLabel,
    this.isCheckingOutgoingStatus = false,
    this.onRecheckOutgoingStatus,
    this.draftId,
    required this.session,
    required this.projects,
    required this.selectedProject,
    required this.availableAgents,
    required this.availableModels,
    this.modelLabels = const {},
    this.syncBlockedReason,
    this.onRetrySync,
    this.effortLevels = const [],
    this.modelContextLimits = const {},
    required this.quotaScope,
    this.quotaModel = '',
    required this.quotaReports,
    required this.selectedAgent,
    required this.selectedModel,
    required this.isNewConversationMode,
    required this.isSending,
    required this.activeStream,
    this.lastDownloadedFilePath,
    this.lastDownloadedFileName,
    this.pendingRetry,
    this.onCancelRetry,
    this.onSendRetryNow,
    this.pendingSchedules = const [],
    this.cancellingScheduleIds = const <String>{},
    this.cancellingRetryConversationIds = const <String>{},
    this.schedulingInFlight = false,
    this.decisionBusyConversationIds = const <String>{},
    this.isDetailLoading = false,
    this.detailFailed = false,
    this.onScheduleSend,
    this.onCancelSchedule,
    this.pendingRetryDecisions = const [],
    this.onConfirmRetryDecision,
    this.onDismissRetryDecision,
    this.onFetchRetryConfig,
    this.onSaveRetryConfig,
    this.pendingClaudeInteraction,
    required this.onSelectProject,
    required this.onSelectAgent,
    required this.onSelectModel,
    required this.onStartNewConversation,
    required this.onSendMessage,
    this.agyAccountId,
    this.newChatPmMode = false,
    this.onNewChatPmModeChanged,
    this.onAgyAccountChanged,
    this.agySandboxModels = const [],
    this.claudeSandboxModels = const [],
    this.codexSandboxModels = const [],
    this.agySandboxRepository,
    this.quotaRepository,
    this.agyAccountStore,
    this.serverBaseUrl = '',
    this.workspaceRoot = '',
    required this.onStopTurn,
    this.onAnswerPermission,
    this.onAnswerPlan,
    required this.onOpenFileBrowser,
    required this.onOpenChangesTab,
    required this.onInspectFileChange,
    required this.onDownloadFile,
    required this.onOpenDownloadedFile,
    this.onRespondClaudeInteraction,
    this.onApprovePlan,
    this.onRejectPlan,
    this.onCancelPlan,
    this.onLoadOlderHistory,
    this.onFetchClaudeExtensions,
    this.onFetchMcpTools,
    this.onOpenTurnAgentMap,
    this.onOpenContextUsage,
    this.pmPlansRepository = const DelegationRepository(),
    this.permissionModeRepository,
    this.asrRepository,
    this.voiceRecorder,
    this.connectEvents,
    this.onOpenCreateProject,
    this.onGitPush,
    this.onOpenGitHistory,
    this.onShareFromStep,
    this.onRecheckAgyVerification,
    this.gitStatus,
    this.projectTotalInputTokens = 0,
    this.projectTotalOutputTokens = 0,
    this.floatingTopHeader,
    this.desktopLeftInset = 0.0,
  });

  final ConversationSession? session;

  /// Tin nhắn vừa gửi từ app (chỉ `sending` và `failed`; `accepted` bị gỡ ngay lập tức)
  final List<OutgoingMessage> outgoingMessages;
  final ValueChanged<OutgoingMessage>? onRetryOutgoing;
  final ValueChanged<OutgoingMessage>? onCancelOutgoing;

  /// Nhãn trạng thái gửi chưa rõ (`pending`/`unknown` hoặc chờ ID tin đầu), tách ngoài danh sách chat.
  final String? outgoingStatusLabel;
  final bool isCheckingOutgoingStatus;
  final VoidCallback? onRecheckOutgoingStatus;

  /// Mã bản nháp riêng cho mỗi phiên chat mới (dùng làm khóa giữ nháp/ảnh độc lập).
  final String? draftId;
  final List<ProjectWorkspace> projects;
  final ProjectWorkspace? selectedProject;
  final List<String> availableAgents;
  final List<String> availableModels;

  /// Nhãn hiển thị theo id model (lấy từ `agy models`)
  final Map<String, String> modelLabels;

  /// Lý do khóa toàn bộ thao tác chat theo trạng thái đồng bộ/kết nối/tải hội thoại
  /// (vd. "Đang tải hội thoại…", "Mất kết nối", "Đang đồng bộ tin mới…", "Đang xác nhận tin đầu…").
  /// Null = đồng bộ sẵn sàng.
  final String? syncBlockedReason;

  /// Thử lại đồng bộ khi [syncBlockedReason] hoặc [detailFailed] báo lỗi / mất kết nối.
  final VoidCallback? onRetrySync;

  /// Mức suy nghĩ (effort) mà CLI của server hỗ trợ; rỗng thì dùng mức dự phòng
  final List<String> effortLevels;

  /// Giới hạn context theo model id, dùng để hiển thị mức đã dùng trên chip context
  final Map<String, int> modelContextLimits;

  /// Phạm vi quota theo model đang chọn ở chatbox (`agy`, `claude`, `codex`)
  final String quotaScope;

  /// Model đang chọn ở chatbox (dùng để chọn nhóm quota bên trong agy)
  final String quotaModel;

  /// Quota theo provider (`agy`, `claude`), lấy từ `/api/quota/<provider>` hoặc `/api/quota`
  final Map<String, QuotaReport> quotaReports;
  final String selectedAgent;
  final String selectedModel;
  final bool isNewConversationMode;
  final bool isSending;
  final ChatTurnStreamState? activeStream;
  final String? lastDownloadedFilePath;
  final String? lastDownloadedFileName;
  final PendingClaudeInteraction? pendingClaudeInteraction;
  final Future<String?> Function(
    PendingClaudeInteraction interaction,
    List<Map<String, String>> answers,
    String decision,
    String feedback,
  )?
  onRespondClaudeInteraction;
  final ValueChanged<ProjectWorkspace> onSelectProject;
  final ValueChanged<String> onSelectAgent;
  final ValueChanged<String> onSelectModel;
  final VoidCallback onStartNewConversation;

  /// Gửi tin nhắn: nội dung chữ (có thể rỗng nếu có ảnh) và danh sách ảnh đính kèm
  final void Function(String text, List<ChatImageAttachment> images)
  onSendMessage;

  /// Tài khoản sandbox của model đang chọn (agy, Claude Code hoặc Codex; null = tài khoản chính).
  /// Tên giữ nguyên từ bản chỉ có agy; giá trị luôn đi cùng provider của [selectedModel].
  final String? agyAccountId;

  /// PM Mode đang bật cho chat mới (chưa có conversation); [onNewChatPmModeChanged] null thì không hiện nút.
  final bool newChatPmMode;
  final ValueChanged<bool>? onNewChatPmModeChanged;

  /// Gọi khi người dùng chọn nhóm model của một tài khoản (hoặc tài khoản chính = null) trong menu CLI.
  final ValueChanged<String?>? onAgyAccountChanged;

  /// Model của từng tài khoản agy sandbox đang đăng nhập. Rỗng thì menu model không hiện nhóm tài khoản.
  final List<AgySandboxModelSet> agySandboxModels;

  /// Model của từng tài khoản Claude Code sandbox đang đăng nhập (nhóm `Claude · <tên>` sau `Claude`).
  final List<AgySandboxModelSet> claudeSandboxModels;

  /// Model của từng tài khoản Codex sandbox đang đăng nhập (nhóm `Codex · <tên>` sau `Codex`).
  final List<AgySandboxModelSet> codexSandboxModels;

  /// Chỉ dùng cho test: thay repository/kho tài khoản mặc định của picker tài khoản agy.
  final AgySandboxRepository? agySandboxRepository;

  /// Chỉ dùng cho test: nguồn quota theo tài khoản Claude/Codex (mặc định `AppDependencies.quota`).
  final QuotaAccountRepository? quotaRepository;
  final ConversationAgyAccountStore? agyAccountStore;

  /// Địa chỉ gốc của Rust server (vd. `http://192.168.1.10:8787`), dùng để tải ảnh đính kèm trong lịch sử
  final String serverBaseUrl;

  /// Thư mục project gốc do server cấu hình (fallback khi chưa có project được chọn)
  final String workspaceRoot;

  final VoidCallback onStopTurn;

  /// Trả lời yêu cầu quyền dùng tool của Claude (`true` = cho phép). Trả về `null` khi máy chủ nhận,
  /// hoặc thông báo lỗi. Không truyền thì thẻ quyền không hiện.
  final Future<String?> Function(String requestId, bool allow)?
  onAnswerPermission;

  /// Quyết định kế hoạch đang chờ duyệt (`ExitPlanMode`) của Claude. Trả về `null` khi máy chủ nhận,
  /// hoặc thông báo lỗi. Không truyền thì thẻ kế hoạch không hiện.
  final Future<String?> Function(
    String requestId,
    PlanDecision decision,
    String feedback,
  )?
  onAnswerPlan;

  /// Lịch tự gửi lại sau rate limit của conversation đang mở (null nếu không có)
  final PendingRetry? pendingRetry;
  final Future<void> Function()? onCancelRetry;

  /// Tin nhắn đã hẹn giờ gửi của mọi conversation (composer chỉ hiện của conversation đang mở)
  final List<ScheduledSend> pendingSchedules;

  /// Lịch hẹn giờ đang chờ máy chủ xác nhận hủy (hiện trạng thái đang hủy)
  final Set<String> cancellingScheduleIds;

  /// Conversation có lịch gửi lại đang chờ máy chủ xác nhận hủy
  final Set<String> cancellingRetryConversationIds;

  /// Đang đặt một lịch hẹn giờ cho conversation này, chờ máy chủ trả lời
  final bool schedulingInFlight;

  /// Conversation đang gửi yêu cầu hẹn gửi lại / bỏ qua quyết định
  final Set<String> decisionBusyConversationIds;

  /// Đang tải chi tiết (lịch sử bước) của conversation đang mở
  final bool isDetailLoading;

  /// Tải chi tiết conversation đang mở bị lỗi
  final bool detailFailed;

  /// Hẹn giờ gửi `prompt` vào conversation đang mở sau `delaySeconds` giây
  final Future<({bool ok, String message})> Function(
    String prompt,
    int delaySeconds,
  )?
  onScheduleSend;

  /// Hủy một tin đã hẹn giờ. Trả về false nếu lịch đã gửi hoặc đã hủy.
  final Future<bool> Function(String id)? onCancelSchedule;

  /// Lượt bị giới hạn đang chờ người dùng quyết định (auto retry tắt)
  final List<RetryDecision> pendingRetryDecisions;

  /// Hẹn gửi lại lượt bị giới hạn; `autoRetry` bật tự động cho các lần sau
  final Future<({bool ok, String message})> Function(bool autoRetry)?
  onConfirmRetryDecision;

  /// Bỏ qua quyết định chờ xác nhận
  final Future<void> Function()? onDismissRetryDecision;

  /// Gửi ngay lịch tự gửi lại đang chờ (bỏ qua giờ hẹn). Trả về kết quả và lý do lỗi nếu có.
  final Future<({bool ok, String message})> Function()? onSendRetryNow;

  /// Gọi server kiểm tra lại trạng thái xác minh tài khoản agy (sau khi người dùng mở link xác minh)
  final Future<AgyVerificationRecheckResult> Function()?
  onRecheckAgyVerification;

  /// Đọc và lưu cấu hình tự gửi lại của conversation đang mở (nút trên thanh model)
  final Future<ConversationRetryConfig?> Function(String conversationId)?
  onFetchRetryConfig;
  final Future<({bool ok, String message})> Function(
    ConversationRetryConfig config,
  )?
  onSaveRetryConfig;
  final VoidCallback onOpenFileBrowser;
  final VoidCallback onOpenChangesTab;
  final void Function(String filePath, GroupedFileChange? change)
  onInspectFileChange;
  final ValueChanged<String> onDownloadFile;
  final ValueChanged<String> onOpenDownloadedFile;
  final ValueChanged<PlanArtifactInfo>? onApprovePlan;
  final void Function(PlanArtifactInfo plan, String feedback)? onRejectPlan;
  final ValueChanged<PlanArtifactInfo>? onCancelPlan;
  final Future<bool?> Function()? onLoadOlderHistory;
  final Future<List<CustomAgentSpec>?> Function(String projectPath)?
  onFetchClaudeExtensions;

  /// Tool MCP của máy chủ cho menu "/" (mục "Công cụ MCP")
  final Future<List<CustomAgentSpec>?> Function()? onFetchMcpTools;

  /// Mở sơ đồ Agent map của MỘT lượt (chip ở hàng actions của thẻ AI). Nhận khoảng của lượt;
  /// sơ đồ chỉ gồm các sub-agent được gọi trong khoảng đó.
  final ValueChanged<TurnSpan>? onOpenTurnAgentMap;

  /// Mở trang/cột Cửa sổ ngữ cảnh khi bấm vào chip context ở khung chat.
  final VoidCallback? onOpenContextUsage;

  /// Nguồn danh sách kế hoạch PM của conversation (chip Sơ đồ phân rã). Mặc định là máy chủ đang kết nối.
  final DelegationRepository pmPlansRepository;

  /// Nguồn đọc/ghi quyền dùng tool (tùy chọn, dùng cho kiểm thử). Mặc định `AppDependencies.permissionMode`.
  final PermissionModeRepository? permissionModeRepository;

  /// Nguồn nhận dạng giọng nói TinyASR & bộ thu âm micro (tùy chọn, dùng cho kiểm thử).
  final AsrRepository? asrRepository;
  final VoiceAudioRecorder? voiceRecorder;

  /// Luồng sự kiện kết nối lại socket (tùy chọn, dùng cho kiểm thử). Mặc định `AppDependencies.socket.connectEvents`.
  final Stream<void>? connectEvents;
  final VoidCallback? onOpenCreateProject;
  final Future<GitPushResponse> Function(String projectPath, String branch)?
  onGitPush;
  final VoidCallback? onOpenGitHistory;

  /// Chia sẻ lịch sử conversation đang mở, bắt đầu từ bước có `stepIndex` này
  final ValueChanged<int>? onShareFromStep;

  /// Trạng thái Git changes thật của dự án đang mở (dùng cho Banner Task & đếm tệp đã cập nhật)
  final ServerGitStatus? gitStatus;

  /// Tổng input/output token của toàn dự án đang mở (hiện trên Banner Task)
  final int projectTotalInputTokens;
  final int projectTotalOutputTokens;

  /// Thanh header Liquid Glass nổi trên luồng chat (tùy chọn, dùng trong DashboardScreen).
  final Widget? floatingTopHeader;

  /// Khoảng đệm bên trái trên Desktop để nội dung chat không bị che bởi Sidebar & Explorer nổi.
  final double desktopLeftInset;

  @override
  State<ChatCanvasView> createState() => _ChatCanvasViewState();
}

class _ChatCanvasViewState extends State<ChatCanvasView> {
  /// Gọi setState từ các extension trong thư mục canvas/ (setState là @protected)
  void _applyState(VoidCallback fn) => setState(fn);
  static const int _pageSize = 20;
  static const int _collapsedTailLines = 5;

  final TextEditingController _promptController = TextEditingController();

  /// Nội dung đang gõ dở của từng conversation (khóa theo [_draftKey]); chuyển conversation thì đổi nội dung ô nhập
  final Map<String, String> _drafts = {};

  /// Tệp hoặc ảnh đính kèm đang chờ gửi cho conversation hiện tại, và của các nháp khác
  List<ChatImageAttachment> _pendingImages = const [];
  final Map<String, List<ChatImageAttachment>> _draftImages = {};

  /// Bộ đếm tác vụ đang đọc byte tệp/ảnh theo ngữ cảnh hội thoại hiện tại (hiện "Đang đọc tệp…")
  int _readingAttachmentsCount = 0;
  int _readingAttachmentsToken = -1;
  final ScrollController _scrollController = ScrollController();
  final FocusNode _inputFocusNode = FocusNode();
  late final VoiceComposerController _voiceController;

  int _loadedTurnCount = _pageSize;

  /// Kế hoạch PM của conversation đang mở (chip Sơ đồ phân rã nằm ở lượt đã lập kế hoạch)
  List<PmPlan> _pmPlans = const <PmPlan>[];
  int _pmPlansRequest = 0;
  String? _cancellingPmPlanId;

  /// Quota riêng của tài khoản agy sandbox đang chọn ở thanh quota đầu chat (tải 1 lần, không polling)
  AgySandboxRepository? _defaultSandboxRepo;
  String? _sandboxQuotaAccountId;
  String? _sandboxQuotaScope;
  QuotaReport? _sandboxQuotaReport;
  int _sandboxQuotaSeq = 0;
  StreamSubscription<void>? _reconnectSub;
  bool _isLoadingMoreTurns = false;
  bool _hasLoadedAllServerHistory = false;
  bool _hasOlderHistoryError = false;
  bool _pendingServerTurnsExpand = false;
  final ValueNotifier<bool> _showScrollToBottomNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<bool> _hasUnreadNewMessagesNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<bool> _composerHiddenOnScrollNotifier =
      ValueNotifier<bool>(false);
  bool _userDragging = false;
  double _lastScrollPixels = 0.0;
  double _scrollAccumDelta = 0.0;
  late final Listenable _scrollBottomIndicatorListenable = Listenable.merge([
    _showScrollToBottomNotifier,
    _hasUnreadNewMessagesNotifier,
  ]);
  late final Listenable _dockVisibilityAndIndicatorListenable =
      Listenable.merge([
        _scrollBottomIndicatorListenable,
        _dockHeightNotifier,
        _composerHiddenOnScrollNotifier,
      ]);
  final ValueNotifier<double> _dockHeightNotifier = ValueNotifier<double>(
    110.0,
  );
  final ValueNotifier<double> _topOverlayHeightNotifier = ValueNotifier<double>(
    16.0,
  );
  late final Listenable _overlayPaddingListenable = Listenable.merge([
    _dockHeightNotifier,
    _topOverlayHeightNotifier,
  ]);
  bool _isTaskRunningExpanded = false;
  String? _dismissedGitAheadHash;
  bool _isPushingGit = false;

  /// Số thứ tự ngữ cảnh hội thoại: tăng mỗi khi đổi conversation / chế độ mới / máy chủ,
  /// dùng để vô hiệu hóa mọi callback bất đồng bộ hoặc menu đã mở từ hội thoại cũ.
  int _conversationActionToken = 0;

  /// Số thứ tự ngữ cảnh tại thời điểm mở PopupMenuButton gần nhất.
  int _openedMenuToken = 0;

  /// Người dùng vừa bấm Dừng: nút đổi thành "Đang dừng…" ngay, và tự mở lại sau một lúc nếu lượt chưa dừng
  bool _stopRequested = false;

  /// Lưu trạng thái mở rộng (show full) của từng đoạn response theo turnIndex
  final Set<int> _expandedResponseTurns = {};

  /// Lưu trạng thái mở rộng (show full) của prompt người dùng theo turnIndex
  final Set<int> _expandedPromptTurns = {};

  /// Cache đo layout thu gọn 5 dòng của prompt người dùng để không phải chạy TextPainter lại khi cuộn
  final Map<int, _CollapsedPromptLayout> _promptLayoutCache = {};

  /// Cache tầng 1 (lịch sử theo từng lượt & file) tách riêng khỏi stream token đang chạy.
  String? _lastSessionId;
  bool _lastIsNewConversationMode = false;
  int _lastHistorySignature = -1;
  final Map<String, ({int version, _ChatTurnGroup group})> _turnGroupCache = {};

  /// Cache tầng 2 (danh sách phẳng đưa vào ListView): cập nhật ngay khi outgoing/stream layout/phân trang đổi.
  int _lastOutgoingHash = 0;
  int _lastStreamLayoutSignature = -1;
  int _lastLoadedTurnCount = -1;
  bool _lastIsLoadingMoreTurns = false;
  bool _lastHasLoadedAllServerHistory = false;
  bool _lastHasOlderHistoryError = false;
  List<_ChatTurnGroup> _cachedAllTurns = const [];
  List<_ChatFlatBlock> _cachedFlatBlocks = const [];

  /// Cache danh sách files thay đổi theo chữ ký đầy đủ để tránh groupRecords lặp lại
  /// nhưng vẫn cập nhật ngay khi tệp ở giữa đổi số dòng hoặc hành động.
  int _lastGroupedFilesSignature = -1;
  String? _lastGroupedFilesSessionId;
  List<GroupedFileChange> _cachedGroupedSessionFiles = const [];
  int _cachedTotalAdded = 0;
  int _cachedTotalRemoved = 0;

  @override
  void initState() {
    super.initState();
    _voiceController = VoiceComposerController(
      repository: widget.asrRepository ?? AppDependencies.asr,
      recorder: widget.voiceRecorder ?? PlatformVoiceAudioRecorder(),
      textController: _promptController,
      serverAddressProvider: () => widget.serverBaseUrl,
      onFocusInput: () {
        if (mounted) _inputFocusNode.requestFocus();
      },
    );
    _scrollController.addListener(_onScroll);
    _subscribeReconnect();
    unawaited(_refreshPmPlans());
    unawaited(_refreshSandboxQuotaIfNeeded(allowSetState: false));
    unawaited(_voiceController.refreshStatus());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToBottom(animated: false);
      _maybeLoadOlderTurns();
    });
  }

  void _subscribeReconnect() {
    final stream = widget.connectEvents ?? AppDependencies.socket.connectEvents;
    _reconnectSub = stream.listen((_) {
      if (!mounted) return;
      unawaited(_refreshPmPlans());
      unawaited(_voiceController.refreshStatus());
      if (_activeSandboxQuotaAccountId != null) {
        unawaited(_refreshSandboxQuotaIfNeeded(force: true));
      }
    });
  }

  @override
  void didUpdateWidget(covariant ChatCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.connectEvents != widget.connectEvents) {
      _reconnectSub?.cancel();
      _subscribeReconnect();
    }
    // Lượt đã dừng hoặc kết thúc: trạng thái "đang dừng" không còn ý nghĩa
    if (!_ChatCanvasViewState._isTurnRunning(widget)) _stopRequested = false;
    // Chỉ tải lại kế hoạch PM khi mở conversation mới, đổi máy chủ, lượt vừa kết thúc,
    // hoặc khi socket reconnect / nhận `pm:plan:update` (không tải lại khi nạp trang cũ hay cập nhật steps).
    final turnJustEnded =
        _ChatCanvasViewState._isTurnRunning(oldWidget) &&
        !_ChatCanvasViewState._isTurnRunning(widget);
    if (oldWidget.session?.id != widget.session?.id ||
        oldWidget.serverBaseUrl != widget.serverBaseUrl ||
        turnJustEnded) {
      unawaited(_refreshPmPlans());
    }
    unawaited(
      _refreshSandboxQuotaIfNeeded(
        // Lượt vừa xong tiêu hao quota của tài khoản sandbox: tải lại số của đúng tài khoản đó
        force:
            oldWidget.serverBaseUrl != widget.serverBaseUrl ||
            oldWidget.agySandboxRepository != widget.agySandboxRepository ||
            oldWidget.quotaRepository != widget.quotaRepository ||
            (turnJustEnded && _activeSandboxQuotaAccountId != null),
        allowSetState: false,
      ),
    );
    final oldId = oldWidget.session?.id;
    final newId = widget.session?.id;
    if (oldId != newId ||
        oldWidget.isNewConversationMode != widget.isNewConversationMode ||
        oldWidget.draftId != widget.draftId ||
        oldWidget.serverBaseUrl != widget.serverBaseUrl) {
      _conversationActionToken++;
      _cancellingPmPlanId = null;
      _stopRequested = false;
      unawaited(_voiceController.cancelRecording(restoreText: false));
      if (oldWidget.serverBaseUrl != widget.serverBaseUrl) {
        unawaited(_voiceController.refreshStatus());
      }
      _readingAttachmentsCount = 0;
      _readingAttachmentsToken = _conversationActionToken;
      _switchDraft(oldWidget);
      _loadedTurnCount = _pageSize;
      _isLoadingMoreTurns = false;
      _hasLoadedAllServerHistory = false;
      _hasOlderHistoryError = false;
      _pendingServerTurnsExpand = false;
      _showScrollToBottomNotifier.value = false;
      _hasUnreadNewMessagesNotifier.value = false;
      _composerHiddenOnScrollNotifier.value = false;
      _userDragging = false;
      _scrollAccumDelta = 0.0;
      _lastScrollPixels = 0.0;
      _expandedResponseTurns.clear();
      _expandedPromptTurns.clear();
      _promptLayoutCache.clear();
      _turnGroupCache.clear();
      _lastSessionId = null;
      _lastHistorySignature = -1;
      _lastOutgoingHash = 0;
      _lastStreamLayoutSignature = -1;
      _lastLoadedTurnCount = -1;
      _lastGroupedFilesSignature = -1;
      _lastGroupedFilesSessionId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scrollToBottom(animated: false);
        _maybeLoadOlderTurns();
      });
    } else {
      // Khi đang ở trong cùng phiên hội thoại mà có thêm bước/tin nhắn mới:
      final oldSteps = oldWidget.session?.steps ?? const [];
      final newSteps = widget.session?.steps ?? const [];
      final oldStepsCount = oldSteps.length;
      final newStepsCount = newSteps.length;
      if (oldStepsCount == 0 && newStepsCount > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _scrollToBottom(animated: false);
          _maybeLoadOlderTurns();
        });
      } else if (oldSteps.isNotEmpty && newSteps.isNotEmpty) {
        final oldFirstKey = stepKey(oldSteps.first);
        final prependedOlder =
            stepKey(newSteps.first) != oldFirstKey &&
            newSteps.any((s) => stepKey(s) == oldFirstKey);
        if (prependedOlder && _pendingServerTurnsExpand) {
          _pendingServerTurnsExpand = false;
          final newTotalTurns = _countTurnGroups(newSteps);
          _loadedTurnCount = math.max(
            _loadedTurnCount,
            math.min(newTotalTurns, _loadedTurnCount + _pageSize),
          );
          _scheduleOlderTurnsCheck();
        }
        // Có bước mới ở cuối (khóa bước cuối đổi). Không so `stepIndex` và không phụ thuộc
        // `newStepsCount > oldStepsCount` vì agy có thể lặp/lùi chỉ số hoặc trượt cửa sổ bước.
        final appendedNewer =
            stepKey(newSteps.last) != stepKey(oldSteps.last) &&
            !oldSteps.any((s) => stepKey(s) == stepKey(newSteps.last));
        if (appendedNewer && _scrollController.hasClients) {
          final pixels = _scrollController.position.pixels;
          if (!_isLoadingMoreTurns && pixels < 120) {
            // Chỉ bám đáy khi cách đáy dưới 120 px và không đang tải lịch sử cũ.
            final animate = !reduceMotionOf(context);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _scrollController.hasClients) {
                _scrollToBottom(animated: animate);
              }
            });
          } else if (pixels >= 120) {
            // Người dùng đang đọc phía trên: giữ nguyên điểm đọc và báo có tin mới.
            if (!_hasUnreadNewMessagesNotifier.value) {
              _hasUnreadNewMessagesNotifier.value = true;
            }
          }
        }
      }
      // Khi khóa đồng bộ vừa gỡ xong, kiểm tra lại nếu banner lịch sử cũ vẫn đang trong khung nhìn
      if ((oldWidget.syncBlockedReason != null ||
              oldWidget.isDetailLoading ||
              oldWidget.detailFailed) &&
          !_isSyncLocked) {
        _scheduleOlderTurnsCheck();
      }
    }
  }

  /// Khóa nháp: conversation đã có id, hoặc `draft:<draftId>` / `new:<projectPath>` cho chat mới
  String _draftKey(ChatCanvasView w) {
    final id = w.session?.id;
    if (!w.isNewConversationMode && id != null && id.isNotEmpty) return id;
    final draft = w.draftId?.trim() ?? '';
    if (draft.isNotEmpty) return 'draft:$draft';
    return 'new:${w.selectedProject?.path ?? ''}';
  }

  /// Lưu nháp của conversation cũ rồi nạp nháp của conversation mới vào ô nhập
  void _switchDraft(ChatCanvasView oldWidget) {
    final oldKey = _draftKey(oldWidget);
    final newKey = _draftKey(widget);
    if (oldKey == newKey) return;
    final typed = _promptController.text;
    if (typed.trim().isEmpty) {
      _drafts.remove(oldKey);
    } else {
      _drafts[oldKey] = typed;
    }
    if (_pendingImages.isEmpty) {
      _draftImages.remove(oldKey);
    } else {
      _draftImages[oldKey] = _pendingImages;
    }
    _pendingImages = _draftImages.remove(newKey) ?? const [];
    final next = _drafts[newKey] ?? '';
    _promptController.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  @override
  void dispose() {
    _voiceController.dispose();
    _reconnectSub?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _promptController.dispose();
    _inputFocusNode.dispose();
    _showScrollToBottomNotifier.dispose();
    _hasUnreadNewMessagesNotifier.dispose();
    _composerHiddenOnScrollNotifier.dispose();
    _dockHeightNotifier.dispose();
    _topOverlayHeightNotifier.dispose();
    super.dispose();
  }

  static bool _isTurnRunning(ChatCanvasView w) {
    final session = w.session;
    return !w.isNewConversationMode &&
        (session?.isInterrupted != true) &&
        (w.isSending ||
            (w.activeStream != null &&
                w.activeStream!.isRunning &&
                w.activeStream!.activeStepType != 'interrupted') ||
            (session != null && session.status == AgentStatus.running));
  }

  /// Lượt của conversation đang hiện còn chạy (stream đang chạy hoặc máy chủ báo trạng thái running).
  bool get _isConversationTurnRunning =>
      (widget.activeStream?.isRunning ?? false) ||
      widget.session?.status == AgentStatus.running;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMobile = MediaQuery.sizeOf(context).width < 760;
    final session = widget.session;
    final isTurnRunning = _isTurnRunning(widget);

    final currentSessionId = session?.id;
    final steps = session?.steps ?? const <AgentStep>[];
    final filesTouched = session?.filesTouched ?? const <FileTouchRecord>[];
    // Tầng 1: chữ ký đầy đủ cho toàn bộ bước (kể cả bước giữa và nội dung cùng độ dài) và tệp chạm tới.
    // Tách hẳn stream đang chạy để mỗi đợt token không dựng lại toàn bộ lịch sử.
    final currentHistorySignature = Object.hash(
      _stepsListSignature(steps),
      _filesTouchedSignature(filesTouched),
    );
    final bool shouldRecomputeTurns =
        _lastSessionId != currentSessionId ||
        _lastIsNewConversationMode != widget.isNewConversationMode ||
        _lastHistorySignature != currentHistorySignature;

    if (shouldRecomputeTurns) {
      _lastSessionId = currentSessionId;
      _lastIsNewConversationMode = widget.isNewConversationMode;
      _lastHistorySignature = currentHistorySignature;
      _cachedAllTurns = (!widget.isNewConversationMode && session != null)
          ? _buildTurnGroups(steps, filesTouched)
          : const <_ChatTurnGroup>[];
    }

    // Tầng 2: danh sách khối phẳng (cập nhật ngay khi danh sách outgoing đổi, bật/tắt stream đứng riêng,
    // phân trang lịch sử cũ hoặc khi tầng 1 vừa tính lại).
    final currentOutgoingHash = _outgoingMessagesSignature(
      widget.outgoingMessages,
    );
    final stream = widget.activeStream;
    final streamRunning = stream != null && stream.isRunning;
    final outgoingNow = visibleOutgoing(
      widget.outgoingMessages,
      steps,
      DateTime.now(),
      turnRunning: isTurnRunning,
    );
    final waitingForPrompt = _isWaitingForPrompt(outgoingNow, stream);
    final liveAttached =
        streamRunning &&
        !waitingForPrompt &&
        _cachedAllTurns.isNotEmpty &&
        session?.status == AgentStatus.running;
    final currentStreamLayoutSignature = Object.hash(
      stream?.conversationId,
      streamRunning,
      stream?.error.isNotEmpty ?? false,
      waitingForPrompt,
      liveAttached,
      widget.onLoadOlderHistory != null,
    );

    final bool shouldRecomputeFlatBlocks =
        shouldRecomputeTurns ||
        _lastOutgoingHash != currentOutgoingHash ||
        _lastStreamLayoutSignature != currentStreamLayoutSignature ||
        _lastLoadedTurnCount != _loadedTurnCount ||
        _lastIsLoadingMoreTurns != _isLoadingMoreTurns ||
        _lastHasLoadedAllServerHistory != _hasLoadedAllServerHistory ||
        _lastHasOlderHistoryError != _hasOlderHistoryError;

    if (shouldRecomputeFlatBlocks) {
      _lastOutgoingHash = currentOutgoingHash;
      _lastStreamLayoutSignature = currentStreamLayoutSignature;
      _lastLoadedTurnCount = _loadedTurnCount;
      _lastIsLoadingMoreTurns = _isLoadingMoreTurns;
      _lastHasLoadedAllServerHistory = _hasLoadedAllServerHistory;
      _lastHasOlderHistoryError = _hasOlderHistoryError;

      final int startIdx = math.max(
        0,
        _cachedAllTurns.length - _loadedTurnCount,
      );
      final visibleTurns = _cachedAllTurns.sublist(startIdx);
      final int remainingOlderTurns = startIdx;

      _cachedFlatBlocks = _buildFlatBlocks(
        visibleTurns: visibleTurns,
        remainingOlderTurns: remainingOlderTurns,
        totalTurnsCount: _cachedAllTurns.length,
      );
    }

    final flatBlocks = _cachedFlatBlocks;

    final Widget backdropLayer = Stack(
      fit: StackFit.expand,
      children: [
        const _TelegramChatWallpaper(),
        flatBlocks.isEmpty
            ? Padding(
                padding: EdgeInsets.only(left: widget.desktopLeftInset),
                child: _buildEmptyOrLoadingBody(context, isMobile),
              )
            : SelectionArea(
                child: NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (notification is ScrollStartNotification) {
                      if (notification.dragDetails != null) {
                        // Khi người dùng bắt đầu cuộn bằng tay -> ẩn bàn phím ngay.
                        FocusManager.instance.primaryFocus?.unfocus();
                        _userDragging = true;
                        _scrollAccumDelta = 0.0;
                        _lastScrollPixels = notification.metrics.pixels;
                      }
                    } else if (notification is ScrollUpdateNotification) {
                      if (isMobile) {
                        _handleMobileScrollDockVisibility(
                          context,
                          notification,
                        );
                      }
                    } else if (notification is ScrollEndNotification) {
                      _userDragging = false;
                      _scrollAccumDelta = 0.0;
                    } else if (notification is OverscrollNotification &&
                        notification.overscroll > 0) {
                      _maybeLoadOlderTurns();
                    }
                    return false;
                  },
                  child: ListenableBuilder(
                    listenable: _overlayPaddingListenable,
                    builder: (context, _) => ListView.builder(
                      controller: _scrollController,
                      reverse: true,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      scrollCacheExtent: const ScrollCacheExtent.pixels(600),
                      addAutomaticKeepAlives: false,
                      padding: EdgeInsets.fromLTRB(
                        widget.desktopLeftInset + (isMobile ? 10 : 28),
                        _topOverlayHeightNotifier.value + (isMobile ? 8 : 12),
                        isMobile ? 10 : 28,
                        // Đệm đáy theo đúng chiều cao thực tế của đảo nổi để tin nhắn cuối không bị che
                        _dockHeightNotifier.value + (isMobile ? 14 : 18),
                      ),
                      itemCount: flatBlocks.length,
                      itemBuilder: (context, index) {
                        final block = flatBlocks[index];
                        return RepaintBoundary(
                          key: ValueKey(block.keyId),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 840),
                              child: _buildFlatBlockItem(
                                context,
                                block,
                                isMobile: isMobile,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
      ],
    );

    final topHeaderColumn = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.floatingTopHeader != null) widget.floatingTopHeader!,
        _budgetTopPinnedBar(context, isMobile, isTurnRunning),
      ],
    );
    final topOverlay = Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: EdgeInsets.only(left: widget.desktopLeftInset),
        child: RepaintBoundary(
          child: _DockSizeMeasurer(
            onHeightChanged: (h) {
              if (mounted &&
                  (_topOverlayHeightNotifier.value - h).abs() > 0.5) {
                _topOverlayHeightNotifier.value = h;
              }
            },
            child: isMobile
                // Nền chuyển sắc mờ nhẹ trên mobile để chữ tin nhắn không lẫn vào thanh trạng thái / header nổi
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          colorScheme.surface.withValues(alpha: 0.90),
                          colorScheme.surface.withValues(alpha: 0.65),
                          colorScheme.surface.withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.45, 1.0],
                      ),
                    ),
                    child: topHeaderColumn,
                  )
                : topHeaderColumn,
          ),
        ),
      ),
    );

    final openConversationId = !widget.isNewConversationMode
        ? (widget.session?.id.trim() ?? '')
        : '';
    final permissionScopeAccountId = openConversationId.isEmpty
        ? ((widget.agyAccountId?.trim() ?? '').isEmpty
              ? null
              : widget.agyAccountId!.trim())
        : null;
    final permissionScopeConversationId = openConversationId.isEmpty
        ? null
        : openConversationId;

    return PermissionModeAccountScope(
      accountId: permissionScopeAccountId,
      conversationId: permissionScopeConversationId,
      child: ComposerAttachmentDrop(
        blockedReason: _attachmentBlockedReason(),
        onDropFiles: _handleDroppedFiles,
        child: Stack(
          fit: StackFit.expand,
          children: [
            backdropLayer,
            Stack(
              fit: StackFit.expand,
              children: [
                topOverlay,
                if (flatBlocks.isNotEmpty)
                  ListenableBuilder(
                    listenable: _dockVisibilityAndIndicatorListenable,
                    builder: (context, _) {
                      final showBtn = _showScrollToBottomNotifier.value;
                      final hasUnread = _hasUnreadNewMessagesNotifier.value;
                      if (!showBtn && !hasUnread) {
                        return const SizedBox.shrink();
                      }
                      final reduceMotion = reduceMotionOf(context);
                      final highContrast = MediaQuery.highContrastOf(context);
                      final dockHeight = _dockHeightNotifier.value;
                      final keyboardOpen =
                          MediaQuery.viewInsetsOf(context).bottom > 0;
                      final dockHidden =
                          isMobile &&
                          !keyboardOpen &&
                          !_shouldForceShowComposerOnLock &&
                          _composerHiddenOnScrollNotifier.value;
                      final bottomSafe = MediaQuery.paddingOf(context).bottom;
                      final targetBottom = dockHidden
                          ? math.max(14.0, bottomSafe + 10.0)
                          : dockHeight + 12;
                      final indicator = Tooltip(
                        message: hasUnread
                            ? 'Có tin nhắn mới — cuộn xuống đáy'
                            : 'Cuộn xuống đoạn chat mới nhất',
                        child: hasUnread
                            ? Material(
                                key: const Key('chat-new-messages-pill'),
                                color: highContrast
                                    ? colorScheme.primary
                                    : colorScheme.primaryContainer,
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: colorScheme.primary.withValues(
                                      alpha: highContrast ? 1.0 : 0.45,
                                    ),
                                    width: highContrast ? 1.2 : 0.85,
                                  ),
                                ),
                                elevation: 4,
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () =>
                                      _scrollToBottom(animated: !reduceMotion),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 8,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          size: 18,
                                          color: highContrast
                                              ? colorScheme.onPrimary
                                              : colorScheme.onPrimaryContainer,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          'Có tin mới',
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelMedium
                                              ?.copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: highContrast
                                                    ? colorScheme.onPrimary
                                                    : colorScheme
                                                          .onPrimaryContainer,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              )
                            : LiquidGlassPill(
                                cornerRadius: 21,
                                shadowBlur: 10,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(21),
                                  onTap: () =>
                                      _scrollToBottom(animated: !reduceMotion),
                                  child: SizedBox(
                                    width: 42,
                                    height: 42,
                                    child: Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 24,
                                      color: colorScheme.onSurface,
                                    ),
                                  ),
                                ),
                              ),
                      );
                      return AnimatedPositioned(
                        duration: reduceMotion
                            ? Duration.zero
                            : const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        right: isMobile ? 12 : 24,
                        bottom: targetBottom,
                        child: reduceMotion
                            ? indicator
                            : AnimatedSize(
                                duration: const Duration(milliseconds: 200),
                                curve: Curves.easeOutCubic,
                                child: indicator,
                              ),
                      );
                    },
                  ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: EdgeInsets.only(left: widget.desktopLeftInset),
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _composerHiddenOnScrollNotifier,
                      builder: (context, hiddenByScroll, child) {
                        final keyboardOpen =
                            MediaQuery.viewInsetsOf(context).bottom > 0;
                        final shouldHide =
                            isMobile &&
                            !keyboardOpen &&
                            !_shouldForceShowComposerOnLock &&
                            hiddenByScroll;
                        final reduceMotion = reduceMotionOf(context);
                        final dur = reduceMotion
                            ? Duration.zero
                            : const Duration(milliseconds: 200);
                        return IgnorePointer(
                          ignoring: shouldHide,
                          child: AnimatedSlide(
                            offset: shouldHide
                                ? const Offset(0, 1.05)
                                : Offset.zero,
                            duration: dur,
                            curve: Curves.easeOutCubic,
                            child: AnimatedOpacity(
                              opacity: shouldHide ? 0.0 : 1.0,
                              duration: dur,
                              curve: Curves.easeOutCubic,
                              child: child,
                            ),
                          ),
                        );
                      },
                      child: RepaintBoundary(
                        child: _DockSizeMeasurer(
                          onHeightChanged: (h) {
                            if (mounted &&
                                (_dockHeightNotifier.value - h).abs() > 0.5) {
                              _dockHeightNotifier.value = h;
                            }
                          },
                          child: _buildBottomDockStack(
                            context,
                            isMobile,
                            isTurnRunning,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  static String _formatTokensShort(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
    if (n >= 1000) return '${(n / 1000).round()}K';
    return '$n';
  }
}

/// Đo chiều cao thực tế của floating dock để làm vùng đệm đáy cho ListView.
class _DockSizeMeasurer extends SingleChildRenderObjectWidget {
  const _DockSizeMeasurer({required this.onHeightChanged, super.child});

  final ValueChanged<double> onHeightChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDockSizeMeasurer(onHeightChanged);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderDockSizeMeasurer renderObject,
  ) {
    renderObject.onHeightChanged = onHeightChanged;
  }
}

class _RenderDockSizeMeasurer extends RenderProxyBox {
  _RenderDockSizeMeasurer(this.onHeightChanged);

  ValueChanged<double> onHeightChanged;
  double? _lastHeight;

  @override
  void performLayout() {
    super.performLayout();
    final h = child?.size.height ?? 0.0;
    if (_lastHeight == null || (h - _lastHeight!).abs() > 0.5) {
      _lastHeight = h;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onHeightChanged(h);
      });
    }
  }
}
