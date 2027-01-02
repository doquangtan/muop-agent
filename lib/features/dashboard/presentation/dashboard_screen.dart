import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/theme/chat_theme_painter.dart';
import 'package:muop_agent/features/api_docs/presentation/api_docs_screen.dart';
import 'package:muop_agent/features/trash/presentation/trash_screen.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/resizable_split.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_global_banner.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';
import 'package:muop_agent/features/update/presentation/update_banner.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/chat/presentation/agy_account_picker.dart'
    show RestConversationAgyAccountStore;
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_panel.dart';
import 'package:muop_agent/features/context_usage/presentation/context_usage_screen.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/domain/pending_new_conversation.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/presentation/interaction_dialogs.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/docker/presentation/docker_screen.dart';
import 'package:muop_agent/features/processes/presentation/process_screen.dart';
import 'package:muop_agent/features/screen/presentation/screen_stream_screen.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/interactions/domain/interactions_repository.dart';
import 'package:muop_agent/features/interactions/presentation/ai_question_dialog.dart';
import 'package:muop_agent/core/config/server_paths.dart';
import 'package:muop_agent/features/agent_map/domain/turn_lanes.dart';
import 'package:muop_agent/features/agent_map/presentation/agent_map_screen.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/projects/domain/projects_repository.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_panel.dart';
import 'package:muop_agent/features/quota/presentation/quota_overview_screen.dart';
import 'package:muop_agent/features/projects/presentation/explore_panel_screen.dart';
import 'package:muop_agent/features/projects/presentation/project_git_history_sheet.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/sftp/presentation/download_queue_view.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/downloaded_file_action.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/data/conversation_sync_controller.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';
import 'package:muop_agent/features/sessions/presentation/conversation_title_dialog.dart';
import 'package:muop_agent/features/sessions/presentation/share_history_sheet.dart';
import 'package:muop_agent/features/sessions/presentation/desktop_conversation_rail.dart';
import 'package:muop_agent/features/setup/presentation/setup_flow.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_hosts_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/state/split_layout_provider.dart';
import 'package:muop_agent/core/state/split_tools_provider.dart';

/// Màn gắn với server đang kết nối: đổi địa chỉ (provider toàn cục) thì dựng lại và tải lại dữ liệu
class DashboardScreen extends ConsumerWidget {
  const DashboardScreen({
    super.key,
    required this.isDarkMode,
    required this.onToggleTheme,
    required this.seedColor,
    required this.onSeedColorChanged,
  });

  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final Color seedColor;
  final ValueChanged<Color> onSeedColorChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    final switchRev = ref.watch(serverSwitchRevisionProvider);
    return DashboardScreenView(
      key: ValueKey('$serverAddress#$switchRev'),
      serverAddress: serverAddress,
      isDarkMode: isDarkMode,
      onToggleTheme: onToggleTheme,
      seedColor: seedColor,
      onSeedColorChanged: onSeedColorChanged,
    );
  }
}

class DashboardScreenView extends ConsumerStatefulWidget {
  const DashboardScreenView({
    super.key,
    required this.serverAddress,
    required this.isDarkMode,
    required this.onToggleTheme,
    required this.seedColor,
    required this.onSeedColorChanged,
    this.socketTransport,
    this.sessionRepository,
    this.chatRepository,
    this.connectionRepository,
    this.interactionsRepository,
    this.projectsRepository,
    this.serverFilesRepository,
    this.syncController,
    this.enableSetupCheck = true,
    this.enableInitialQuotaFetch = true,
  });

  final String serverAddress;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final Color seedColor;
  final ValueChanged<Color> onSeedColorChanged;
  final SocketTransport? socketTransport;
  final SessionRepository? sessionRepository;
  final ChatRepository? chatRepository;
  final ConnectionRepository? connectionRepository;
  final InteractionsRepository? interactionsRepository;
  final ProjectsRepository? projectsRepository;
  final ServerFilesRepository? serverFilesRepository;
  final ConversationSyncController? syncController;
  final bool enableSetupCheck;
  final bool enableInitialQuotaFetch;

  @override
  ConsumerState<DashboardScreenView> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreenView>
    with WidgetsBindingObserver {
  static const String _pendingNewStorageFile = 'pending_new_conversations.json';
  static const Duration _pendingNewMaxAge = Duration(days: 7);

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  /// Trang SSH / Docker / log đang mở trong vùng chính (desktop), xếp chồng lên màn hình chính
  final List<_PanelEntry> _panelPages = [];
  SplitToolKind? _activePanelTool;
  bool _isSplitCustomizerExpanded = false;
  final GlobalKey _chatHostKey = GlobalKey();
  final PanelHeaderNotifier _panelHeaderNotifier = PanelHeaderNotifier();
  final ValueNotifier<ExploreTarget> _exploreTargetNotifier =
      ValueNotifier<ExploreTarget>(const ExploreTarget(projectRoot: ''));
  late final SocketTransport _socketTransport;
  late final ChatRepository _chatRepo;
  late final ConnectionRepository _connectionRepo;
  late final InteractionsRepository _interactionsRepo;
  late final ProjectsRepository _projectsRepo;
  late final ServerFilesRepository _serverFilesRepo;
  late final SessionRepository _sessionsRepo;
  late final ConversationSyncController _syncController;
  late final bool _ownsSyncController;
  final TextEditingController _searchController = TextEditingController();

  String get _serverAddress => widget.serverAddress;
  bool _isRemoteConnected = false;
  bool _isSocketLive = false;
  String _remoteHostName = '';
  // Thư mục gốc lấy từ server (meta), không đoán đường dẫn trên client
  String _serverWorkspaceRoot = '';
  String _serverHomeDir = '';

  /// Danh sách tóm tắt sidebar (không chứa steps chi tiết của hội thoại local).
  List<ConversationSession> _sessions = [];
  List<ProjectWorkspace> _projects = [];
  List<String> _availableModels = defaultModels;
  Map<String, String> _modelLabels = {};

  /// Model của từng tài khoản agy sandbox đang đăng nhập (từ `meta:update`)
  List<AgySandboxModelSet> _agySandboxModels = const [];

  /// Model của từng tài khoản Claude Code / Codex sandbox đang đăng nhập (từ `meta:update`)
  List<AgySandboxModelSet> _claudeSandboxModels = const [];
  List<AgySandboxModelSet> _codexSandboxModels = const [];

  /// Mức suy nghĩ (effort) do CLI của server hỗ trợ; rỗng cho tới khi có meta
  List<String> _effortLevels = const [];
  Map<String, int> _modelContextLimits = {};
  final List<String> _availableAgents = defaultAgents;
  // Quota theo provider, lấy qua REST đúng màn hình đang mở (xem `_refreshQuota`)
  final Map<String, QuotaReport> _quotaReports = {};
  // Yêu cầu quota mới nhất: kết quả của yêu cầu cũ hơn bị bỏ qua
  int _quotaRequestSeq = 0;
  // Phạm vi đã yêu cầu lần gần nhất (null: chưa yêu cầu)
  String? _quotaFetchedScope;
  // Provider (claude-cli / agy / codex) của các cuộc chat vừa gửi, dùng khi session chưa có trong sidebar
  final Map<String, String> _sourceByConversation = {};

  ProjectWorkspace? _activeChatProject;
  String _selectedAgent = 'Coordinator';
  String _selectedModel = 'claude-cli:claude-sonnet-5-5';
  // Model người dùng đã chọn theo từng conversation ('__new__' cho cuộc chat mới chưa có id)
  final Map<String, String> _modelBySession = {};
  bool _isNewConversationMode = false;
  bool _isSendingPrompt = false;
  bool _sendDispatchBusy = false;

  /// Mã bản nháp riêng cho mỗi lần mở chat mới (thay khóa chung `pending_optimistic`).
  String _currentDraftId = newDraftId();

  /// Tài khoản sandbox (agy, Claude Code hoặc Codex) đã chọn cho chat mới, gắn với `_newChatAccountDraftId`;
  /// đổi bản nháp (mở hội thoại khác, tạo chat mới, sau lượt đầu) thì lựa chọn tự trở về tài khoản chính.
  String? _newChatAccountId;
  String _newChatAccountDraftId = '';

  String? get _pendingAccountId =>
      _isNewConversationMode && _newChatAccountDraftId == _currentDraftId
      ? _newChatAccountId
      : null;

  /// PM Mode bật cho chat mới, gắn với `_newChatPmDraftId`: đổi bản nháp (mở hội thoại khác, tạo chat mới,
  /// sau lượt đầu) thì tự tắt. Lượt đầu gửi `pmMode: true`; sau đó trạng thái PM do máy chủ giữ theo conversation.
  bool _newChatPmMode = false;
  String _newChatPmDraftId = '';

  bool get _pendingPmMode =>
      _isNewConversationMode &&
      _newChatPmMode &&
      _newChatPmDraftId == _currentDraftId;

  /// Tài khoản đang gắn với từng hội thoại có sẵn (`''` = tài khoản chính), đọc từ máy chủ một lần
  /// khi mở hội thoại hoặc biết sau lượt bàn giao. Mỗi hội thoại chỉ thuộc một provider nên một bảng đủ dùng.
  final Map<String, String> _convAccount = {};

  /// Tài khoản người dùng chọn trong menu model cho hội thoại có sẵn (`''` = tài khoản chính).
  /// Khác tài khoản đang gắn thì lượt kế đi qua bàn giao liên tục.
  final Map<String, String> _chosenAccount = {};
  final Set<String> _accountFetchTried = {};

  /// Tài khoản hiệu lực của hội thoại có sẵn: lựa chọn của người dùng, nếu không thì tài khoản đang gắn.
  String _effectiveConvAccount(String cid) =>
      _chosenAccount[cid] ?? _convAccount[cid] ?? '';

  /// Provider hỗ trợ tài khoản sandbox (`agy`, `claude-cli`, `codex`).
  bool _sourceSupportsAccount(String source) =>
      source == 'agy' || source == 'claude-cli' || source == 'codex';

  /// Tài khoản truyền xuống menu model: chat mới dùng lựa chọn của bản nháp, chat có sẵn dùng tài
  /// khoản hiệu lực của hội thoại (chỉ khi hội thoại thuộc provider có tài khoản sandbox).
  String? get _openAccountId {
    if (_isNewConversationMode) return _pendingAccountId;
    final id = _selectedSessionId;
    if (id == null ||
        id.isEmpty ||
        !_sourceSupportsAccount(_sourceOfConversation(id))) {
      return null;
    }
    final account = _effectiveConvAccount(id);
    return account.isEmpty ? null : account;
  }

  /// Provider có tài khoản sandbox nào đang đăng nhập không (không có thì khỏi hỏi máy chủ tài khoản của hội thoại).
  bool _hasSandboxAccounts(String source) => switch (source) {
    'agy' => _agySandboxModels.isNotEmpty,
    'claude-cli' => _claudeSandboxModels.isNotEmpty,
    'codex' => _codexSandboxModels.isNotEmpty,
    _ => false,
  };

  /// Tài khoản sandbox [accountId] có dùng được cho [model] không: chặn tài khoản đã biết là của provider khác
  /// (ví dụ lượt chia sẻ lịch sử gửi model khác provider với nhóm đang chọn). Tài khoản chưa nằm trong
  /// danh sách nào (vừa đăng xuất) vẫn được gửi để máy chủ báo lỗi rõ, không âm thầm rơi về tài khoản chính.
  bool _accountFitsModel(String accountId, String model) {
    final provider = _sourceFromModel(splitModelAccount(model).base);
    if (provider == kOpencodeProvider) return false;
    final own = switch (provider) {
      'claude-cli' => _claudeSandboxModels,
      'codex' => _codexSandboxModels,
      _ => _agySandboxModels,
    };
    if (own.any((s) => s.accountId == accountId)) return true;
    final others = switch (provider) {
      'claude-cli' => [..._codexSandboxModels, ..._agySandboxModels],
      'codex' => [..._claudeSandboxModels, ..._agySandboxModels],
      _ => [..._claudeSandboxModels, ..._codexSandboxModels],
    };
    return !others.any((s) => s.accountId == accountId);
  }

  /// Đọc tài khoản đang gắn của hội thoại [cid] một lần (không lặp, không hẹn giờ):
  /// agy qua `/api/conversation/agy-account`, Claude/Codex qua `/api/conversation/cli-account`.
  Future<void> _loadConvAccount(String cid, String source) async {
    if (cid.isEmpty ||
        _convAccount.containsKey(cid) ||
        !_hasSandboxAccounts(source) ||
        !_accountFetchTried.add(cid)) {
      return;
    }
    final String? account;
    if (source == 'agy') {
      final result = await const RestConversationAgyAccountStore().fetchAccount(
        _serverAddress,
        cid,
      );
      if (!result.ok) return;
      account = result.data ?? '';
    } else {
      final repo = source == 'codex'
          ? AppDependencies.codexSandbox
          : AppDependencies.claudeSandbox;
      final result = await repo.getConversationAccount(_serverAddress, cid);
      if (!result.ok) return;
      account = result.data?.accountId ?? '';
    }
    if (!mounted) return;
    setState(() => _convAccount[cid] = account ?? '');
  }

  /// Các tin đầu của phiên chat mới đang chờ ID hoặc tra cứu trạng thái, khóa theo `draftId`.
  final Map<String, PendingNewConversation> _pendingNewByDraft = {};

  /// Trạng thái bong bóng gửi tạm (`sending` / `sent` / `failed`), bản ghi đối soát (`pending` / `unknown`),
  /// và khóa chống gửi lặp độc lập theo `clientMessageId`.
  OutgoingDispatchState _outgoingState = const OutgoingDispatchState();

  /// Các `clientMessageId` đang gọi `GET /api/chat/message-status` để chặn gọi trùng.
  final Set<String> _checkingStatusIds = {};

  /// Theo dõi chuyển pha và event luồng tin mới của [_syncController].
  ConversationSyncPhase? _lastObservedSyncPhase;
  String? _lastObservedSyncRootId;
  int _lastObservedSyncEventSeq = 0;

  /// Rail hội thoại được ghim (mở rộng hẳn) trên desktop; mặc định hiện sidebar
  bool _showDesktopSidebar = true;

  /// Cột "Cửa sổ ngữ cảnh" bên phải (desktop). Mobile mở màn hình riêng nên không dùng cờ này.
  bool _showContextPanel = false;

  /// Cột "Quota các CLI" bên phải (desktop). Loại trừ với [_showContextPanel]; mobile mở màn hình riêng.
  bool _showQuotaPanel = false;

  /// Tăng khi socket báo quota đổi để [QuotaOverviewSlot] tự đồng bộ realtime mà không polling.
  int _quotaOverviewRefreshSeq = 0;
  bool _railHovered = false;

  /// File đang mở ở vùng xem file bên trái của chế độ split
  String? _viewerFilePath;
  ({String path, String name})? _lastDownloadedFile;

  String? _selectedSessionId;
  bool _isLoading = true;
  String _searchQuery = '';

  /// Số conversation đang hiện theo tên project (mặc định 5, mỗi lần "Xem thêm" cộng 5)
  final Map<String, int> _visibleSessionCounts = {};

  /// Trạng thái mở/đóng từng project do người dùng tự chọn; khóa theo tên để thứ tự project đổi
  /// (conversation đang chạy đẩy project lên đầu) không làm đổi trạng thái của project khác
  final Map<String, bool> _folderOpen = {};
  final Map<String, ExpansibleController> _folderControllers = {};

  /// Đang gửi lệnh xóa: hiện "Đang xóa…" và khóa menu (chống bấm đúp)
  final Set<String> _deletingSessionIds = {};
  final Set<String> _deletingProjectNames = {};

  /// Đang dọn các conversation cũ không ghim vào Thùng rác
  bool _cleaningOldConversations = false;
  String _cleaningStatusLabel = '';

  /// Đang gửi lệnh ghim/bỏ ghim: hiện "Đang ghim…" và khóa menu (chống bấm đúp)
  final Set<String> _pinningSessionIds = {};
  final Set<String> _pinningProjectNames = {};

  StreamSubscription<List<SessionSummary>>? _sessionsSummaryListSub;
  StreamSubscription<SessionSummary>? _sessionSummarySub;
  StreamSubscription<ServerMeta>? _metaSub;
  StreamSubscription<String>? _sessionRemovedSub;
  StreamSubscription<bool>? _socketStatusSub;
  StreamSubscription<List<ProjectWorkspace>>? _projectsSub;
  StreamSubscription<void>? _quotasSub;
  StreamSubscription<List<PendingRetry>>? _retrySub;
  StreamSubscription<List<ScheduledSend>>? _scheduleSub;
  StreamSubscription<List<RetryDecision>>? _retryDecisionSub;
  List<RetryDecision> _pendingRetryDecisions = const [];
  StreamSubscription<ScheduleResult>? _scheduleResultSub;
  List<ScheduledSend> _pendingSchedules = const [];

  /// Lịch hẹn giờ đang chờ máy chủ xác nhận hủy (hiện trạng thái đang hủy)
  final Set<String> _cancellingScheduleIds = {};

  /// Conversation có lịch gửi lại đang chờ máy chủ xác nhận hủy
  final Set<String> _cancellingRetryConversations = {};

  /// Conversation đang gửi yêu cầu hẹn gửi lại / bỏ qua quyết định
  final Set<String> _decisionBusyConversations = {};

  /// Trạng thái Git changes thật của dự án đang mở (dùng cho Banner Task & Tab Changes)
  ServerGitStatus? _activeGitStatus;
  String _activeGitStatusPath = '';
  bool _isFetchingGitStatus = false;
  DateTime? _lastGitStatusFetchAt;

  /// Tăng mỗi khi có thay đổi do người dùng: đối soát trả về sau đó thì bỏ kết quả cũ
  int _retryEpoch = 0;

  /// Conversation đang đặt lịch hẹn giờ, chờ máy chủ trả lời (mỗi lần đặt một phần tử)
  final List<String> _schedulingConversationIds = [];

  /// Danh sách lịch tự gửi lại hiện tại (cập nhật theo event `retry:update`)
  List<PendingRetry> _pendingRetries = const [];

  List<AIQuestion> _pendingAIQuestions = [];
  PendingClaudeInteraction? _pendingClaudeInteraction;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _socketTransport = widget.socketTransport ?? AppDependencies.socket;
    _chatRepo = widget.chatRepository ?? AppDependencies.chat;
    _connectionRepo = widget.connectionRepository ?? AppDependencies.connection;
    _interactionsRepo =
        widget.interactionsRepository ?? AppDependencies.interactions;
    _projectsRepo = widget.projectsRepository ?? AppDependencies.projects;
    _serverFilesRepo =
        widget.serverFilesRepository ?? AppDependencies.serverFiles;
    _sessionsRepo = widget.sessionRepository ?? AppDependencies.sessions;
    _ownsSyncController = widget.syncController == null;
    _syncController =
        widget.syncController ??
        ConversationSyncController(
          gateway: _socketTransport,
          serverAddress: widget.serverAddress,
          sessionRepository: _sessionsRepo,
        );
    _isSocketLive = _syncController.state.isSocketLive;
    _syncController.addListener(_onSyncStateChanged);
    _bindRealtimeSocketStreams();
    // Sau khung hình đầu: tải dữ liệu và mở màn kiểm tra cài đặt không chạy trong pha build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_restorePendingNewConversations());
        unawaited(_initEnvironmentAndLoad());
      }
    });
  }

  @override
  void didUpdateWidget(covariant DashboardScreenView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _syncController.updateServerAddress(widget.serverAddress);
      _pendingNewByDraft.clear();
      _outgoingState = const OutgoingDispatchState();
      _checkingStatusIds.clear();
      _currentDraftId = newDraftId();
      unawaited(_restorePendingNewConversations());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    final sid = _selectedSessionId;
    if (!_isNewConversationMode && sid != null && sid.isNotEmpty) {
      unawaited(_syncController.onAppResume());
    }
    unawaited(_reconcileAllUnconfirmedMessages());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncController.removeListener(_onSyncStateChanged);
    if (_ownsSyncController) {
      _syncController.dispose();
    }
    _sessionsSummaryListSub?.cancel();
    _sessionSummarySub?.cancel();
    _metaSub?.cancel();
    _sessionRemovedSub?.cancel();
    _socketStatusSub?.cancel();
    _projectsSub?.cancel();
    _quotasSub?.cancel();
    _retrySub?.cancel();
    _scheduleSub?.cancel();
    _retryDecisionSub?.cancel();
    _scheduleResultSub?.cancel();
    _searchController.dispose();
    _panelHeaderNotifier.dispose();
    _exploreTargetNotifier.dispose();
    super.dispose();
  }

  /// Kiểm tra xem hội thoại [conversationId] có đang mở và sẵn sàng nhận thao tác ghi không.
  /// Dùng chung cho mọi callback thay đổi dữ liệu (gửi, dừng, hẹn giờ, hủy lịch, quyền, plan, câu hỏi).
  bool _canMutateConversation(String? conversationId) {
    final cid = conversationId?.trim() ?? '';
    if (!_isSocketLive || _isNewConversationMode || cid.isEmpty) return false;
    if (_selectedSessionId != cid) return false;
    final sync = _syncController.state;
    return sync.canInteract &&
        (sync.rootId == cid || sync.requestedConversationId == cid);
  }

  /// Tương tác đang chờ của phiên đang chọn (câu hỏi AI, câu hỏi/kế hoạch Claude, lịch retry/hẹn giờ).
  /// Không hỏi định kỳ: gọi khi vào pha synced của [ConversationSyncController] hoặc sau thao tác ghi.
  void _refreshActiveInteractions() {
    _refreshAIQuestions();
    _refreshClaudeInteraction();
    _refreshRetryState();
  }

  /// Đọc từ máy chủ lịch gửi lại, quyết định và tin hẹn giờ của conversation đang mở,
  /// để hiện ngay khi mở conversation (không phụ thuộc event socket đã phát trước đó).
  Future<void> _refreshRetryState({String? conversationId}) async {
    final cid = conversationId ?? _selectedSessionId;
    if (_isNewConversationMode || cid == null || cid.isEmpty) return;
    final epoch = _retryEpoch;
    final state = await _interactionsRepo.fetchConversationRetryState(
      address: _serverAddress,
      conversationId: cid,
    );
    // Bỏ qua nếu đã chuyển conversation hoặc có thay đổi do người dùng xảy ra trong lúc chờ
    if (!mounted || state == null || _selectedSessionId != cid) return;
    if (epoch != _retryEpoch) return;
    setState(() {
      _pendingRetries = [
        ..._pendingRetries.where((r) => r.conversationId != cid),
        if (state.pending != null &&
            !_cancellingRetryConversations.contains(cid))
          _keepStart(state.pending!),
      ];
      _pendingRetryDecisions = [
        ..._pendingRetryDecisions.where((d) => d.conversationId != cid),
        if (state.decision != null && !_decisionBusyConversations.contains(cid))
          state.decision!,
      ];
      _pendingSchedules = [
        ..._pendingSchedules.where((s) => s.conversationId != cid),
        ...state.schedules.where((s) => !_cancellingScheduleIds.contains(s.id)),
      ];
    });
  }

  /// Giữ mốc bắt đầu đếm ngược của cùng một lịch, để vòng tiến độ không bị đặt lại khi đối soát
  PendingRetry _keepStart(PendingRetry incoming) {
    final existing = _pendingRetries
        .where(
          (r) =>
              r.conversationId == incoming.conversationId &&
              r.attempt == incoming.attempt,
        )
        .firstOrNull;
    return incoming.withStartedAt(existing?.startedAt ?? DateTime.now());
  }

  Future<void> _refreshAIQuestions() async {
    final activeSession = _activeSession;
    if (activeSession == null) {
      setState(() => _pendingAIQuestions = []);
      return;
    }

    final questions = await _interactionsRepo.fetchAIQuestions(
      activeSession.id,
    );
    if (!mounted) return;

    setState(() {
      _pendingAIQuestions = questions.where((q) => q.isPending).toList();
    });

    // Hiển thị dialog nếu có câu hỏi mới chờ trả lời
    for (final question in _pendingAIQuestions) {
      if (question.answer == null && question.isPending) {
        _showAIQuestionDialog(question);
        break;
      }
    }
  }

  Future<void> _refreshClaudeInteraction() async {
    final session = _activeSession;
    final canHaveClaudePending =
        session != null && session.source == 'claude-cli';
    if (!canHaveClaudePending) {
      if (_pendingClaudeInteraction != null) {
        setState(() => _pendingClaudeInteraction = null);
      }
      return;
    }
    final interaction = await _interactionsRepo.fetchPendingClaudeInteraction(
      session.id,
    );
    if (!mounted) return;
    if (interaction?.toolUseId == _pendingClaudeInteraction?.toolUseId &&
        interaction?.conversationId ==
            _pendingClaudeInteraction?.conversationId) {
      return;
    }
    setState(() => _pendingClaudeInteraction = interaction);
  }

  Future<String?> _respondClaudeInteraction(
    PendingClaudeInteraction interaction,
    List<Map<String, String>> answers,
    String decision,
    String feedback,
  ) async {
    if (!_canMutateConversation(interaction.conversationId)) {
      return _computeSyncBlockedReason() ??
          'Hội thoại đang đồng bộ, vui lòng chờ.';
    }
    final error = await _interactionsRepo.respondClaudeInteraction(
      conversationId: interaction.conversationId,
      toolUseId: interaction.toolUseId,
      projectPath:
          _activeChatProject?.path ?? _activeSession?.projectPath ?? '',
      model: _effectiveModel,
      decision: decision,
      answers: answers,
      feedback: feedback,
    );
    if (!mounted) return error;
    if (error == null) {
      setState(() => _pendingClaudeInteraction = null);
    }
    unawaited(_refreshClaudeInteraction());
    unawaited(_syncController.reconcile());
    return error;
  }

  void _showAIQuestionDialog(AIQuestion question) {
    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AIQuestionDialog(
        question: question,
        onAnswered: () {
          _refreshAIQuestions();
          if (!_isNewConversationMode && _selectedSessionId != null) {
            unawaited(_syncController.reconcile());
          }
        },
      ),
    );
  }

  /// Splash kiểm tra cài đặt trên server đang chọn; thiếu mục nào thì mở wizard cài đặt.
  /// Gọi khi mở app. Khi đổi IP từ màn Cài đặt, màn đó đã tự mở luồng (xem `ServerConfigSection`)
  /// nên chỉ mở lại khi địa chỉ này chưa được kiểm tra.
  Future<void> _runSetupCheck() async {
    if (!mounted || !widget.enableSetupCheck) return;
    final address = _serverAddress;
    if (!ref.read(setupCheckedAddressProvider.notifier).claim(address)) return;
    await runSetupFlow(
      Navigator.of(context),
      address,
      // Đóng splash rồi mở hộp thoại IP; đổi máy chủ sẽ dựng lại dashboard và kiểm tra lại
      onChangeServer: () => unawaited(_openSettings()),
    );
  }

  void _bindRealtimeSocketStreams() {
    _socketStatusSub = _connectionRepo.socketConnectionStream.listen((
      connected,
    ) {
      if (!mounted) return;
      _syncController.setSocketLive(connected);
      setState(() {
        _isSocketLive = connected;
        if (connected) {
          _isRemoteConnected = true;
        }
      });
      if (connected) {
        unawaited(_reconcileAllUnconfirmedMessages());
        unawaited(_refreshActiveGitStatus(force: true));
      }
    });

    // Lắng nghe cập nhật Projects độc lập
    _projectsSub = _projectsRepo.projectsUpdateStream.listen((projects) {
      if (!mounted) return;
      setState(() {
        _projects = projects;
        if (_activeChatProject != null) {
          _activeChatProject = _projects.firstWhere(
            (p) => p.name == _activeChatProject!.name,
            orElse: () => _activeChatProject!,
          );
        }
      });
      unawaited(_refreshActiveGitStatus(force: true));
    });

    // Server báo quota đổi: tải lại quota của màn đang mở
    _quotasSub = _sessionsRepo.quotasChangedStream.listen((_) {
      if (!mounted) return;
      unawaited(_refreshQuota());
      if (_showQuotaPanel) {
        setState(() => _quotaOverviewRefreshSeq++);
      } else {
        _quotaOverviewRefreshSeq++;
      }
    });

    _retryDecisionSub = _interactionsRepo.retryDecisionStream.listen((list) {
      if (!mounted) return;
      setState(() => _pendingRetryDecisions = list);
    });
    _scheduleSub = _interactionsRepo.scheduleUpdateStream.listen((list) {
      if (!mounted) return;
      setState(() => _pendingSchedules = list);
    });
    _scheduleResultSub = _interactionsRepo.scheduleResultStream.listen((r) {
      if (!mounted || r.ok) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            r.error.isNotEmpty
                ? 'Tin hẹn giờ chưa gửi được: ${r.error}'
                : 'Tin hẹn giờ chưa gửi được',
          ),
          backgroundColor: context.scheme.error,
        ),
      );
    });

    _retrySub = _interactionsRepo.retryUpdateStream.listen((retries) {
      if (!mounted) return;
      setState(() {
        _pendingRetries = retries;
      });
    });

    // Sidebar tách riêng khỏi kho chi tiết ChatView: chỉ nhận SessionSummary qua `sessions:list` và `session:summary`.
    _sessionsSummaryListSub = _sessionsRepo.sessionsSummaryListStream.listen((
      summaries,
    ) {
      if (!mounted) return;
      _applySessionSummaries(summaries);
    });

    _sessionSummarySub = _sessionsRepo.sessionSummaryStream.listen((summary) {
      if (!mounted) return;
      _applySingleSessionSummary(summary);
    });

    _metaSub = _sessionsRepo.metaStream.listen((meta) {
      if (!mounted) return;
      _applyServerMeta(meta);
    });

    _sessionRemovedSub = _sessionsRepo.sessionRemovedStream.listen((id) {
      if (!mounted) return;
      _applySessionRemoved(id);
    });
  }

  /// Stream có thể đến trước lịch sử.
  (OutgoingDispatchState, bool) _reconcileOutgoing(
    ConversationSyncState sync,
    bool hasNewFlowEvent,
  ) {
    var persistedPendingChanged = false;
    var nextOutgoing = _outgoingState;
    for (final step in sync.steps) {
      if (step.type != 'USER_INPUT') continue;
      final cmid = step.clientMessageId.trim();
      if (cmid.isEmpty) continue;
      if (nextOutgoing.containsId(cmid) ||
          !nextOutgoing.settledIds.contains(cmid)) {
        nextOutgoing = settleOutgoingFromSocket(nextOutgoing, cmid);
      }
      final removedDrafts = <String>[];
      _pendingNewByDraft.forEach((draftKey, pending) {
        if (pending.matchesClientMessageId(cmid)) {
          removedDrafts.add(draftKey);
        }
      });
      if (removedDrafts.isNotEmpty) {
        for (final key in removedDrafts) {
          _pendingNewByDraft.remove(key);
        }
        persistedPendingChanged = true;
      }
    }
    final room = sync.rootId ?? sync.requestedConversationId;
    if (room != null) {
      nextOutgoing = reconcileUnlinkedOutgoing(
        nextOutgoing,
        room,
        sync.steps,
        requestedId: sync.requestedConversationId,
        turnEnded:
            hasNewFlowEvent &&
            sync.activeStream?.isRunning != true &&
            sync.session?.status != AgentStatus.running,
      );
    }
    return (nextOutgoing, persistedPendingChanged);
  }

  /// Phản ứng với nguồn dữ liệu duy nhất của ChatView local ([ConversationSyncController]).
  void _onSyncStateChanged() {
    if (!mounted) return;
    final sync = _syncController.state;
    final prevPhase = _lastObservedSyncPhase;
    final prevRoot = _lastObservedSyncRootId;
    final hasNewFlowEvent =
        sync.messageFlowEventSeq != _lastObservedSyncEventSeq;
    _lastObservedSyncPhase = sync.phase;
    _lastObservedSyncRootId = sync.rootId;
    _lastObservedSyncEventSeq = sync.messageFlowEventSeq;

    final (nextOutgoing, persistedPendingChanged) = _reconcileOutgoing(
      sync,
      hasNewFlowEvent,
    );

    final enteredSynced =
        sync.phase == ConversationSyncPhase.synced &&
        (prevPhase != ConversationSyncPhase.synced || prevRoot != sync.rootId);

    setState(() {
      _isSocketLive = sync.isSocketLive;
      if (sync.isSocketLive) _isRemoteConnected = true;
      _outgoingState = nextOutgoing;

      // Chuẩn hóa selection theo rootId mà server xác nhận qua ACK watch.
      if (!_isNewConversationMode &&
          sync.rootId != null &&
          sync.rootId!.isNotEmpty &&
          _selectedSessionId != null &&
          _selectedSessionId == sync.requestedConversationId &&
          _selectedSessionId != sync.rootId) {
        _selectedSessionId = sync.rootId;
      }

      // Cập nhật metadata trên sidebar từ session đã sync (không đổi lựa chọn).
      final syncedSession = sync.session;
      if (syncedSession != null && syncedSession.id.isNotEmpty) {
        final summary = SessionSummary.fromConversationSession(syncedSession);
        _upsertSidebarSummaryInPlace(summary);
        if (syncedSession.isInterrupted ||
            syncedSession.status == AgentStatus.interrupted ||
            syncedSession.status == AgentStatus.completed) {
          _isSendingPrompt = false;
        }
      }
      _syncDefaultSelections();
    });

    if (persistedPendingChanged) {
      unawaited(_persistPendingNewConversations());
    }
    if (enteredSynced) {
      _syncExploreTarget();
      _refreshActiveInteractions();
      unawaited(_refreshActiveGitStatus(force: true));
    }
  }

  /// Cập nhật một mục sidebar tại chỗ từ [SessionSummary]; không chạm kho chi tiết và không đổi selection.
  void _upsertSidebarSummaryInPlace(SessionSummary summary) {
    if (summary.id.isEmpty) return;
    final metaSession = summary.toMetadataSession();
    final idx = _sessions.indexWhere((s) => s.id == summary.id);
    if (idx >= 0) {
      _sessions[idx] = metaSession;
    } else {
      _sessions.insert(0, metaSession);
    }
    _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _recomputeProjectSidebarCounts(summary.projectName, summary.updatedAt);
  }

  void _recomputeProjectSidebarCounts(String projectName, DateTime updatedAt) {
    if (projectName.isEmpty) return;
    final pIndex = _projects.indexWhere((p) => p.name == projectName);
    if (pIndex < 0) return;
    final p = _projects[pIndex];
    final projectSessions = _sessions
        .where((s) => s.projectName == p.name)
        .toList();
    final count = projectSessions.length;
    final running = projectSessions
        .where((s) => s.status == AgentStatus.running)
        .length;
    final nextProjects = List<ProjectWorkspace>.of(_projects);
    nextProjects[pIndex] = p.copyWith(
      sessionCount: count,
      runningCount: running,
      lastActiveAt: updatedAt,
    );
    _projects = nextProjects;
    if (_activeChatProject?.name == p.name) {
      _activeChatProject = _projects[pIndex];
    }
  }

  /// `session:summary`: cập nhật tóm tắt từng conversation riêng lẻ trên sidebar.
  void _applySingleSessionSummary(SessionSummary summary) {
    setState(() {
      _isRemoteConnected = true;
      _upsertSidebarSummaryInPlace(summary);
    });
  }

  /// `sessions:list`: danh sách tóm tắt sidebar (không kèm steps, không ghi đè kho chi tiết).
  void _applySessionSummaries(List<SessionSummary> summaries) {
    ConversationSession? autoSelected;
    setState(() {
      _isRemoteConnected = true;
      final incoming = [for (final s in summaries) s.toMetadataSession()];
      if (summaries.length >= 500) {
        for (final existing in _sessions) {
          if (!incoming.any((s) => s.id == existing.id)) {
            incoming.add(existing);
          }
        }
      }
      incoming.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      _sessions = incoming;
      _isLoading = false;

      final hadSelection = _selectedSessionId != null;
      _syncDefaultSelections();
      if (!hadSelection &&
          !_isNewConversationMode &&
          _selectedSessionId != null) {
        autoSelected = _sessions
            .where((s) => s.id == _selectedSessionId)
            .firstOrNull;
      }
    });

    if (autoSelected != null) {
      _openSelectedRoom(autoSelected!);
    }
    _syncExploreTarget();
  }

  void _openSelectedRoom(ConversationSession session) {
    unawaited(
      _syncController.openConversation(session.id, seedSummary: session),
    );
  }

  /// `meta:update`: máy chủ, project, danh sách model
  void _applyServerMeta(ServerMeta meta) {
    setState(() {
      _isRemoteConnected = true;
      _remoteHostName = meta.hostname;
      _serverWorkspaceRoot = meta.workspaceRoot;
      _serverHomeDir = meta.homeDir;
      _projects = List<ProjectWorkspace>.of(meta.projects);
      if (_activeChatProject != null) {
        _activeChatProject = _projects.firstWhere(
          (p) => p.name == _activeChatProject!.name,
          orElse: () => _activeChatProject!,
        );
      }
      if (meta.availableModels.isNotEmpty) {
        _availableModels = meta.availableModels;
        _modelLabels = meta.modelLabels;
        _effortLevels = meta.effortLevels;
        _modelContextLimits = meta.modelContextLimits;
      }
      _agySandboxModels = meta.agySandboxModels;
      _claudeSandboxModels = meta.claudeSandboxModels;
      _codexSandboxModels = meta.codexSandboxModels;
      _syncDefaultSelections();
    });
  }

  bool _isSessionRunningNow(ConversationSession session) {
    if (session.isInterrupted) return false;
    if (session.status == AgentStatus.running) return true;
    final sync = _syncController.state;
    if ((sync.rootId == session.id ||
            sync.requestedConversationId == session.id) &&
        sync.activeStream?.isRunning == true) {
      return true;
    }
    return false;
  }

  void _showDeleteMessage(String text) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(text)));
  }

  /// Hộp thoại xác nhận xóa: người dùng chủ động mở để xác nhận
  Future<bool> _confirmDelete({
    required String title,
    required String message,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const Key('delete-confirm-button'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Xóa'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _renameSession(ConversationSession session) async {
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ConversationTitleDialog(
        title: session.title,
        onSave: (title) async {
          final address = _serverAddress;
          final result = await _sessionsRepo.setConversationTitle(
            address: address,
            conversationId: session.id,
            title: title,
          );
          final summaries = await _sessionsRepo.fetchRemoteSessionSummaries(
            address,
          );
          if (mounted && summaries != null) _applySessionSummaries(summaries);
          if (summaries?.any((s) => s.id == session.id && s.title == title) ==
              true) {
            return null;
          }
          if (!result.ok) return result.error;
          return 'Đã lưu nhưng chưa xác nhận được tiêu đề trong danh sách.';
        },
      ),
    );
  }

  /// Ghim hoặc bỏ ghim conversation. Hiện "Đang ghim…" ngay, chỉ đổi trạng thái khi máy chủ xác nhận,
  /// rồi đối soát bằng GET danh sách (không dựa riêng vào socket).
  Future<void> _togglePinSession(ConversationSession session) async {
    if (_pinningSessionIds.contains(session.id)) return;
    final pinned = !session.pinned;
    setState(() => _pinningSessionIds.add(session.id));
    final result = await _sessionsRepo.setConversationPinned(
      address: _serverAddress,
      conversationId: session.id,
      pinned: pinned,
    );
    if (!mounted) return;
    setState(() => _pinningSessionIds.remove(session.id));
    if (!result.ok) {
      _showDeleteMessage(result.error);
      return;
    }
    final summaries = await _sessionsRepo.fetchRemoteSessionSummaries(
      _serverAddress,
    );
    if (!mounted || summaries == null) return;
    _applySessionSummaries(summaries);
  }

  /// Ghim hoặc bỏ ghim project. Hiện "Đang ghim…" ngay, chỉ đổi trạng thái khi máy chủ xác nhận,
  /// rồi đối soát bằng GET `/api/meta` (không dựa riêng vào socket).
  Future<void> _togglePinProject(ProjectWorkspace project) async {
    if (_pinningProjectNames.contains(project.name)) return;
    final pinned = !project.pinned;
    setState(() => _pinningProjectNames.add(project.name));
    final result = await _projectsRepo.setProjectPinned(
      address: _serverAddress,
      name: project.name,
      pinned: pinned,
    );
    if (!mounted) return;
    setState(() => _pinningProjectNames.remove(project.name));
    if (!result.ok) {
      _showDeleteMessage(result.error);
      return;
    }
    final meta = await _sessionsRepo.fetchRemoteMeta(_serverAddress);
    if (!mounted || meta == null) return;
    _applyServerMeta(meta);
  }

  /// Xóa (ẩn) conversation. Chỉ đổi danh sách khi máy chủ xác nhận, rồi đối soát bằng GET.
  Future<void> _deleteConversation(ConversationSession session) async {
    if (_deletingSessionIds.contains(session.id)) return;
    if (_isSessionRunningNow(session)) {
      _showDeleteMessage(
        'Conversation đang chạy. Hãy dừng lượt trước khi xóa.',
      );
      return;
    }
    final confirmed = await _confirmDelete(
      title: 'Xóa conversation?',
      message:
          'Conversation "${session.title}" sẽ bị ẩn khỏi muop. Lịch sử gốc của agent trên máy chủ vẫn còn.',
    );
    if (!confirmed || !mounted) return;
    setState(() => _deletingSessionIds.add(session.id));
    final result = await _sessionsRepo.deleteConversation(
      address: _serverAddress,
      conversationId: session.id,
    );
    if (!mounted) return;
    setState(() => _deletingSessionIds.remove(session.id));
    if (!result.ok) {
      _showDeleteMessage(result.error);
      return;
    }
    final wasSelected = _selectedSessionId == session.id;
    if (wasSelected) {
      _startNewConversationInProject(_activeChatProject);
    }
    await _reconcileAfterDelete(removedSessionId: session.id);
    _showDeleteMessage('Đã xóa conversation');
  }

  /// Thu gọn mọi project trong sidebar (có animation với tile đang hiển thị) và ghi nhớ lựa chọn
  /// cho cả các tile đang ngoài khung nhìn.
  void _collapseAllWorkspaces() {
    setState(() {
      for (final p in _projects) {
        _folderOpen[p.name] = false;
      }
      for (final name in _folderControllers.keys) {
        _folderOpen[name] = false;
      }
    });
    for (final c in _folderControllers.values) {
      try {
        if (c.isExpanded) c.collapse();
      } catch (_) {
        // Tile đã ra khỏi khung nhìn (chưa/không còn gắn controller): trạng thái đã ghi ở _folderOpen
      }
    }
  }

  /// Dọn các conversation quá 30 ngày không tương tác và không ghim vào Thùng rác.
  /// Phản hồi ngay trong khung hình đầu, kiểm tra số lượng thật từ máy chủ trước khi hỏi xác nhận,
  /// rồi đối soát lại danh sách bằng GET sau khi máy chủ xác nhận.
  Future<void> _cleanOldConversations() async {
    if (_cleaningOldConversations) return;
    setState(() {
      _cleaningOldConversations = true;
      _cleaningStatusLabel = 'Đang kiểm tra…';
    });

    final preview = await _sessionsRepo.cleanOldConversations(
      address: _serverAddress,
      olderThanDays: 30,
      dryRun: true,
    );
    if (!mounted) return;
    if (!preview.ok) {
      setState(() {
        _cleaningOldConversations = false;
        _cleaningStatusLabel = '';
      });
      _showDeleteMessage(preview.error);
      return;
    }
    if (preview.cleanedCount == 0) {
      setState(() {
        _cleaningOldConversations = false;
        _cleaningStatusLabel = '';
      });
      _showDeleteMessage(
        preview.message.isNotEmpty
            ? preview.message
            : 'Không có conversation nào quá 30 ngày không ghim cần dọn',
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Dọn conversation cũ?'),
        content: Text(
          'Chuyển ${preview.cleanedCount} conversation quá 1 tháng (${preview.olderThanDays} ngày) '
          'không tương tác, không ghim và không đang chạy vào Thùng rác?\n\n'
          'Bạn có thể khôi phục lại trong Thùng rác.',
        ),
        actions: [
          TextButton(
            key: const Key('clean-old-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const Key('clean-old-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Chuyển vào Thùng rác'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (confirmed != true) {
      setState(() {
        _cleaningOldConversations = false;
        _cleaningStatusLabel = '';
      });
      return;
    }

    setState(() => _cleaningStatusLabel = 'Đang dọn…');
    final result = await _sessionsRepo.cleanOldConversations(
      address: _serverAddress,
      olderThanDays: preview.olderThanDays,
      dryRun: false,
    );
    if (!mounted) return;
    setState(() {
      _cleaningOldConversations = false;
      _cleaningStatusLabel = '';
    });
    if (!result.ok) {
      _showDeleteMessage(result.error);
      await _reconcileAfterDelete();
      return;
    }
    if (_selectedSessionId != null &&
        result.cleanedIds.contains(_selectedSessionId)) {
      _startNewConversationInProject(_activeChatProject);
    }
    await _reconcileAfterDelete();
    _showDeleteMessage(
      result.message.isNotEmpty
          ? result.message
          : 'Đã chuyển ${result.cleanedCount} conversation vào Thùng rác',
    );
  }

  /// Xóa (ẩn) project và mọi conversation của nó. Thư mục trên máy chủ không bị xóa.
  Future<void> _deleteProject(ProjectWorkspace project) async {
    if (_deletingProjectNames.contains(project.name)) return;
    final hasRunning = _sessions.any(
      (s) => s.projectName == project.name && _isSessionRunningNow(s),
    );
    if (hasRunning) {
      _showDeleteMessage(
        'Project đang có lượt chạy. Hãy dừng lượt trước khi xóa.',
      );
      return;
    }
    final confirmed = await _confirmDelete(
      title: 'Xóa project "${project.name}"?',
      message: 'Project và mọi conversation trong đó sẽ bị ẩn khỏi muop. Thư mục project trên máy chủ KHÔNG bị xóa.',
    );
    if (!confirmed || !mounted) return;
    setState(() => _deletingProjectNames.add(project.name));
    final result = await _projectsRepo.deleteProject(
      address: _serverAddress,
      name: project.name,
    );
    if (!mounted) return;
    setState(() => _deletingProjectNames.remove(project.name));
    if (!result.ok) {
      _showDeleteMessage(result.error);
      return;
    }
    final selectedInProject = _sessions.any(
      (s) => s.id == _selectedSessionId && s.projectName == project.name,
    );
    if (_activeChatProject?.name == project.name) {
      setState(() => _activeChatProject = null);
    }
    if (selectedInProject) {
      _startNewConversationInProject(null);
    }
    await _reconcileAfterDelete(removedProjectName: project.name);
    _showDeleteMessage('Đã xóa project');
  }

  /// Sau khi máy chủ xác nhận xóa: lấy lại danh sách thật (GET) và bỏ mục đã xóa khỏi bộ nhớ.
  Future<void> _reconcileAfterDelete({
    String? removedSessionId,
    String? removedProjectName,
  }) async {
    final results = await Future.wait([
      _sessionsRepo.fetchRemoteSessionSummaries(_serverAddress),
      _sessionsRepo.fetchRemoteMeta(_serverAddress),
    ]);
    if (!mounted) return;
    final summaries = results[0] as List<SessionSummary>?;
    final meta = results[1] as ServerMeta?;
    if (meta != null) _applyServerMeta(meta);
    if (summaries != null) _applySessionSummaries(summaries);
    setState(() {
      _sessions.removeWhere(
        (s) =>
            s.id == removedSessionId ||
            (removedProjectName != null && s.projectName == removedProjectName),
      );
      if (removedProjectName != null) {
        _projects.removeWhere((p) => p.name == removedProjectName);
      }
    });
  }

  /// Menu "⋯" của project: mọi thao tác trên hàng tiêu đề gom vào đây (ghim, conversation mới, Git, xóa)
  Widget _buildProjectMenu(
    BuildContext context,
    ProjectWorkspace project, {
    required bool closeDrawerOnTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final deleting = _deletingProjectNames.contains(project.name);
    final pinning = _pinningProjectNames.contains(project.name);
    final busyLabel = deleting
        ? 'Đang xóa…'
        : pinning
        ? (project.pinned ? 'Đang bỏ ghim…' : 'Đang ghim…')
        : null;

    Widget row(IconData icon, String label, {Color? color}) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 17, color: color ?? colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Text(label, style: TextStyle(color: color)),
      ],
    );

    return AnimatedSwitcher(
      duration: reduceMotionOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      child: busyLabel != null
          ? Row(
              key: ValueKey('project-busy-${project.name}'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const ThrottledSpinner(size: 10, strokeWidth: 1.6),
                const SizedBox(width: 6),
                Text(
                  busyLabel,
                  style: textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            )
          : PopupMenuButton<String>(
              key: Key('sidebar-project-menu-${project.name}'),
              tooltip: 'Tùy chọn project',
              padding: EdgeInsets.zero,
              iconSize: 15,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 28),
              icon: Icon(
                Icons.more_horiz_rounded,
                size: 15,
                color: colorScheme.onSurfaceVariant,
              ),
              onSelected: (value) {
                switch (value) {
                  case 'pin':
                    unawaited(_togglePinProject(project));
                  case 'new':
                    _startNewConversationInProject(project);
                  case 'git':
                    _openGitHistorySheet(project);
                  case 'delete':
                    unawaited(_deleteProject(project));
                }
                if ((value == 'new' || value == 'git') &&
                    closeDrawerOnTap &&
                    Navigator.of(context).canPop()) {
                  Navigator.of(context).pop();
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem<String>(
                  key: const Key('sidebar-pin-project'),
                  value: 'pin',
                  child: row(
                    project.pinned
                        ? Icons.push_pin_rounded
                        : Icons.push_pin_outlined,
                    project.pinned ? 'Bỏ ghim' : 'Ghim lên đầu danh sách',
                    color: colorScheme.onSurface,
                  ),
                ),
                PopupMenuItem<String>(
                  key: const Key('sidebar-project-new'),
                  value: 'new',
                  child: row(
                    Icons.add_rounded,
                    'Conversation mới trong project',
                  ),
                ),
                PopupMenuItem<String>(
                  key: const Key('sidebar-project-git'),
                  value: 'git',
                  child: row(
                    Icons.account_tree_outlined,
                    'Git tree & lịch sử commit',
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  key: const Key('sidebar-delete-project'),
                  value: 'delete',
                  child: row(
                    Icons.delete_outline_rounded,
                    'Xóa project',
                    color: colorScheme.error,
                  ),
                ),
              ],
            ),
    );
  }

  /// Menu "⋯" của một conversation trong sidebar: đổi tiêu đề, ghim/bỏ ghim và xóa.
  /// Đang xử lý thì hiện trạng thái bận tại chỗ (không biến mất rồi hiện lại).
  Widget _buildConversationMenu(ConversationSession session) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final deleting = _deletingSessionIds.contains(session.id);
    final pinning = _pinningSessionIds.contains(session.id);
    final busyLabel = deleting
        ? 'Đang xóa…'
        : pinning
        ? (session.pinned ? 'Đang bỏ ghim…' : 'Đang ghim…')
        : null;
    return AnimatedSwitcher(
      duration: reduceMotionOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      child: busyLabel != null
          ? Row(
              key: ValueKey('busy-${session.id}'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const ThrottledSpinner(size: 10, strokeWidth: 1.6),
                const SizedBox(width: 6),
                Text(
                  busyLabel,
                  style: textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            )
          : PopupMenuButton<String>(
              key: Key('sidebar-session-menu-${session.id}'),
              tooltip: 'Tùy chọn',
              padding: EdgeInsets.zero,
              iconSize: 15,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 28),
              icon: Icon(
                Icons.more_horiz_rounded,
                size: 15,
                color: colorScheme.onSurfaceVariant,
              ),
              onSelected: (value) {
                if (value == 'rename') _renameSession(session);
                if (value == 'pin') _togglePinSession(session);
                if (value == 'delete') _deleteConversation(session);
              },
              itemBuilder: (context) => [
                const PopupMenuItem<String>(
                  value: 'rename',
                  child: Row(
                    children: [
                      Icon(Icons.edit_outlined, size: 17),
                      SizedBox(width: 8),
                      Text('Đổi tiêu đề'),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  key: const Key('sidebar-pin-conversation'),
                  value: 'pin',
                  child: Row(
                    children: [
                      Icon(
                        session.pinned
                            ? Icons.push_pin_rounded
                            : Icons.push_pin_outlined,
                        size: 17,
                        color: colorScheme.onSurface,
                      ),
                      const SizedBox(width: 8),
                      Text(session.pinned ? 'Bỏ ghim' : 'Ghim lên đầu project'),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  key: const Key('sidebar-delete-conversation'),
                  enabled: !_isSessionRunningNow(session),
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(
                        Icons.delete_outline_rounded,
                        size: 17,
                        color: context.scheme.error,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'Xóa conversation',
                        style: TextStyle(color: context.scheme.error),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  /// `session:removed`: conversation đã bị xoá hoặc ẩn khỏi máy chủ.
  void _applySessionRemoved(String id) {
    _syncController.handleSessionRemoved(id);
    setState(() {
      _sessions = _sessions.where((s) => s.id != id).toList();
    });
  }

  Future<void> _initEnvironmentAndLoad() async {
    setState(() => _isLoading = true);
    _connectionRepo.connectSocket(_serverAddress);
    if (widget.enableInitialQuotaFetch) {
      unawaited(_refreshQuota());
    }
    unawaited(_runSetupCheck());
    await _refreshSessions(silent: false);
  }

  Future<void> _refreshSessions({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() => _isLoading = true);
    }

    if (_isSocketLive) {
      _sessionsRepo.requestSync();
      return;
    }

    // Socket chưa kết nối: đọc danh sách tóm tắt sidebar & metadata qua HTTP (không đọc streams/detail).
    final results = await Future.wait([
      _sessionsRepo.fetchRemoteSessionSummaries(_serverAddress),
      _sessionsRepo.fetchRemoteMeta(_serverAddress),
    ]);
    if (!mounted) return;
    final summaries = results[0] as List<SessionSummary>?;
    final meta = results[1] as ServerMeta?;
    if (summaries == null && meta == null) {
      setState(() {
        _isRemoteConnected = false;
        _isLoading = false;
      });
      return;
    }
    if (meta != null) _applyServerMeta(meta);
    if (summaries != null) _applySessionSummaries(summaries);
  }

  /// Model mặc định theo provider: ưu tiên model đầu tiên cùng provider (Claude mặc định là Sonnet 5.5)
  String _defaultModelFor(String source) {
    const claudeDefault = 'claude-cli:claude-sonnet-5-5';
    final sameProvider = _availableModels
        .where((m) => _sourceFromModel(m) == source)
        .toList();
    final pool = sameProvider.isNotEmpty ? sameProvider : _availableModels;
    if (pool.isEmpty) {
      return switch (source) {
        'codex' => 'codex:',
        kOpencodeProvider => kOpencodeModelPrefix,
        _ => claudeDefault,
      };
    }
    // Model đầu tiên trong danh sách; nếu nhóm có nhiều mức thì dùng mức Medium
    final first = pool.first;
    final group = groupModels(
      pool,
      _modelLabels,
      effortLevels: resolveEffortLevels(_effortLevels),
    ).firstWhere((g) => g.options.any((o) => o.id == first));
    return group.preferredOption().id;
  }

  /// Model kèm mức đã dùng trong conversation, lấy từ bản ghi server (`selectedModel`, ghi khi lượt bắt đầu).
  /// Conversation cũ chưa có bản ghi thì lấy model gốc của lượt phản hồi gần nhất, mức lấy theo mặc định của nhóm.
  /// Trả null nếu không có lịch sử hoặc không khớp danh sách model.
  String? _modelFromHistory(ConversationSession? session) {
    if (session == null) return null;
    final saved = session.selectedModel;
    if (saved.isNotEmpty) {
      return _availableModels.contains(saved) ? saved : null;
    }
    String raw = '';
    String rawEffort = '';
    for (final step in session.steps.reversed) {
      if (step.model.isNotEmpty) {
        raw = step.model;
        rawEffort = step.modelEffort;
        break;
      }
    }
    if (raw.isEmpty) return null;
    if (session.source == 'agy') {
      final candidate = 'agy:$raw';
      return _availableModels.contains(candidate) ? candidate : null;
    }
    if (session.source == kOpencodeProvider) {
      final base = raw.startsWith(kOpencodeModelPrefix)
          ? raw
          : '$kOpencodeModelPrefix$raw';
      final effort = rawEffort.trim();
      if (effort.isNotEmpty) {
        final withVariant = '$base#$effort';
        if (_availableModels.contains(withVariant)) return withVariant;
      }
      if (_availableModels.contains(base)) return base;
      final groups = groupModels(
        _availableModels,
        _modelLabels,
        effortLevels: resolveEffortLevels(_effortLevels),
      );
      final group = groups.where((g) => g.id == base).firstOrNull;
      return group
          ?.preferredOption(currentEffort: effort.isEmpty ? null : effort)
          .id;
    }
    if (session.source == 'codex') {
      final direct = raw.startsWith('codex:') ? raw : 'codex:$raw';
      if (_availableModels.contains(direct)) return direct;
      final groups = groupModels(
        _availableModels,
        _modelLabels,
        effortLevels: resolveEffortLevels(_effortLevels),
      );
      final group = groups.where((g) => g.id == direct).firstOrNull;
      return group?.preferredOption().id;
    }
    final id = raw.replaceFirst(RegExp(r'-\d{8}$'), '');
    final candidate = 'claude-cli:$id';
    final groups = groupModels(
      _availableModels,
      _modelLabels,
      effortLevels: resolveEffortLevels(_effortLevels),
    );
    final group = groups.where((g) => g.id == candidate).firstOrNull;
    return group?.preferredOption().id;
  }

  static String _sourceFromModel(String model) {
    if (model.startsWith(kOpencodeModelPrefix)) {
      return kOpencodeProvider;
    }
    if (model.startsWith('codex:')) {
      return 'codex';
    }
    if (model.startsWith('claude-cli:') ||
        model == 'sonnet' ||
        model == 'opus' ||
        model == 'haiku') {
      return 'claude-cli';
    }
    return 'agy';
  }

  /// Khoá ghi nhớ model: id conversation đang chọn, hoặc '__new__' khi chưa có conversation
  String get _effectiveModel =>
      (_selectedModel.isEmpty || _selectedModel == 'default')
      ? 'claude-cli:claude-sonnet-5-5'
      : _selectedModel;

  String get _modelMemoryKey {
    if (_isNewConversationMode) return '__new__';
    final id = _selectedSessionId;
    return (id == null || id.isEmpty) ? '__new__' : id;
  }

  /// Provider của một conversation: `source` trong danh sách, hoặc provider đã biết từ lượt gửi trước.
  /// Conversation đang mở chưa có trong danh sách thì dùng provider đang chọn; còn lại rỗng.
  String _sourceOfConversation(String cid) {
    for (final s in _sessions) {
      if (s.id == cid && s.source.isNotEmpty) return s.source;
    }
    final known = _sourceByConversation[cid];
    if (known != null && known.isNotEmpty) return known;
    if (cid.isNotEmpty && cid == _selectedSessionId) return _activeSource;
    return '';
  }

  /// Provider của cuộc chat đang chọn.
  /// Ưu tiên `source` của session trên server; nếu session vừa tạo chưa có trong
  /// snapshot thì dùng `source` từ phản hồi `chat:send`; cuối cùng suy ra từ model.
  String get _activeSource {
    final id = _selectedSessionId;
    if (id != null && id.isNotEmpty) {
      for (final s in _sessions) {
        if (s.id == id && s.source.isNotEmpty) return s.source;
      }
      final known = _sourceByConversation[id];
      if (known != null && known.isNotEmpty) return known;
    }
    return _sourceFromModel(_selectedModel);
  }

  String _getAgentForSession(ConversationSession? session) {
    if (session == null) return 'Coordinator';
    // Session của claude-cli, codex và opencode chỉ dùng agent Coordinator
    if (session.source == 'claude-cli' ||
        session.source == 'codex' ||
        session.source == kOpencodeProvider) {
      return 'Coordinator';
    }
    // Session của agy dùng agent của agy
    return 'Coordinator';
  }

  void _syncDefaultSelections() {
    if (_selectedSessionId == null &&
        !_isNewConversationMode &&
        _sessions.isNotEmpty) {
      _selectedSessionId = _sessions.first.id;
    }

    // Xác định model phù hợp dựa trên session được chọn
    final currentSess = _activeSession;
    // Thứ tự ưu tiên: model người dùng vừa chọn trong phiên này → model đã dùng trong conversation
    // (lịch sử) → model mặc định. Conversation mới không có lịch sử nên luôn dùng mặc định.
    final remembered = _modelBySession[_modelMemoryKey];
    final provider = _activeSource;
    final historyModel = _isNewConversationMode
        ? null
        : _modelFromHistory(currentSess);
    // Model người dùng vừa chọn cho conversation này được giữ cho lượt kế tiếp, kể cả khi khác provider
    // (lượt đó đi qua bàn giao, xem `needsHandoff`)
    if (remembered != null && _availableModels.contains(remembered)) {
      _selectedModel = remembered;
    } else if (historyModel != null &&
        _sourceFromModel(historyModel) == provider) {
      _selectedModel = historyModel;
    } else {
      _selectedModel = _defaultModelFor(provider);
    }

    if (_selectedModel == 'default' ||
        !_availableModels.contains(_selectedModel)) {
      _selectedModel = _availableModels.isNotEmpty
          ? _defaultModelFor(provider)
          : 'claude-cli:claude-sonnet-5-5';
    }

    // Đồng bộ agent dựa trên session
    _selectedAgent = _getAgentForSession(currentSess);

    // Conversation đang mở quyết định project đang hiển thị (header, git, file...).
    // Trước đây chỉ gán khi `_activeChatProject == null`, nên mở conversation bằng
    // đường khác ngoài `_selectConversation` (khôi phục, đổi rootId, gửi xong...)
    // giữ nguyên project cũ và header báo sai project.
    if (!_isNewConversationMode && currentSess != null) {
      final sessProject = _projectOfSession(currentSess);
      if (sessProject != null) _activeChatProject = sessProject;
    } else if (_activeChatProject == null && _projects.isNotEmpty) {
      _activeChatProject = _projects.first;
    }
  }

  /// Project của conversation: khớp theo đường dẫn rồi theo tên; không có trong
  /// danh sách thì dựng từ chính conversation (không đoán project đầu tiên).
  ProjectWorkspace? _projectOfSession(ConversationSession s) {
    if (s.projectName.isEmpty && s.projectPath.isEmpty) return null;
    for (final p in _projects) {
      if (s.projectPath.isNotEmpty && p.path == s.projectPath) return p;
    }
    for (final p in _projects) {
      if (s.projectName.isNotEmpty && p.name == s.projectName) return p;
    }
    return ProjectWorkspace(
      id: s.projectName,
      name: s.projectName,
      path: s.projectPath,
      sessionCount: 1,
      runningCount: 0,
    );
  }

  /// Gửi một lượt tới đúng đích theo model, dùng chung cho gửi mới và gửi lại tin lỗi:
  /// gửi thẳng, hoặc bàn giao sang provider/tài khoản khác (xem [dispatchChatPrompt]).
  Future<ChatSendResult> _dispatchPrompt({
    required String prompt,
    required String projectPath,
    required String conversationId,
    required String model,
    required List<ChatImageAttachment> images,
    required String agentName,
    required String clientMessageId,
    String accountId = '',
    bool pmMode = false,
  }) async {
    // Model khác provider với conversation đang mở, hoặc cùng provider nhưng khác tài khoản (Main ↔ sandbox,
    // sandbox ↔ sandbox): lượt đi qua bàn giao (continuation). Conversation đích trả về được giao diện chuyển sang.
    final outcome = await dispatchChatPrompt(
      repo: _chatRepo,
      address: _serverAddress,
      prompt: prompt,
      projectPath: projectPath,
      conversationId: conversationId,
      model: model,
      conversationSource: _sourceOfConversation(conversationId),
      conversationAccountId: _convAccount[conversationId] ?? '',
      chosenAccountId: conversationId.isEmpty
          ? null
          : _chosenAccount[conversationId],
      newChatAccountId: accountId,
      newChatPmMode: pmMode,
      agentName: agentName,
      images: images,
      clientMessageId: clientMessageId,
    );
    final r = outcome.result;
    if (outcome.handedOff &&
        outcome.accountId != null &&
        r.ok &&
        r.conversationId.isNotEmpty) {
      // Hội thoại đích mang đúng tài khoản đã chọn; hội thoại nguồn giữ tài khoản cũ
      _convAccount[r.conversationId] = outcome.accountId!;
      _chosenAccount.remove(conversationId);
    }
    return r;
  }

  /// Conversation đang mở, tra đúng theo id (ưu tiên bản đầy đủ từ [ConversationSyncController]).
  ConversationSession? get _openConversationExact {
    final id = _selectedSessionId;
    if (_isNewConversationMode || id == null || id.isEmpty) return null;
    final synced = _syncController.session;
    if (synced != null &&
        (synced.id == id ||
            _syncController.rootId == id ||
            _syncController.state.requestedConversationId == id)) {
      return synced;
    }
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Khóa tin đang gửi của khung chat hiện tại: `draftId` riêng cho chat mới hoặc ID room.
  String get _outgoingKeyForView => _isNewConversationMode
      ? _currentDraftId
      : (_selectedSessionId ?? _currentDraftId);

  bool _canSubmitChatPrompt({
    required bool isNewChat,
    required String targetConvId,
  }) {
    if (!_isSocketLive) return false;
    if (isNewChat) {
      final pending = _pendingNewByDraft[_currentDraftId];
      if (pending != null && pending.isWaitingForRoomId) return false;
      return true;
    }
    if (!_canMutateConversation(targetConvId)) return false;
    if (_pendingRetryFor(targetConvId) != null) return false;
    if (_pendingSchedules.any((s) => s.conversationId == targetConvId)) {
      return false;
    }
    return true;
  }

  /// [model] ghi đè model gửi (dùng khi chia sẻ lịch sử, nơi người dùng chọn model riêng).
  Future<void> _handleSendPrompt(
    String promptText,
    List<ChatImageAttachment> images, {
    String? model,
  }) async {
    if (_sendDispatchBusy) return;
    final openConv = _openConversationExact;
    final targetProjectPath =
        (openConv != null && openConv.projectPath.isNotEmpty)
        ? openConv.projectPath
        : (_activeChatProject?.path ?? _serverWorkspaceRoot);
    final isNewChat =
        _isNewConversationMode || (_selectedSessionId ?? '').isEmpty;
    final targetConvId = isNewChat ? '' : _selectedSessionId!;
    final effectiveModel = (model != null && model.isNotEmpty)
        ? model
        : _effectiveModel;

    if (!_canSubmitChatPrompt(
      isNewChat: isNewChat,
      targetConvId: targetConvId,
    )) {
      return;
    }

    final draftId = _currentDraftId;
    final targetKey = isNewChat ? draftId : targetConvId;
    final clientMessageId = newOutgoingId();
    if (_outgoingState.isBlockedFromSubmit(clientMessageId)) return;

    // Chỉ lượt đầu của chat mới mang tài khoản sandbox (agy gửi `agyAccountId`, Claude/Codex gửi model có hậu
    // tố `@id`); tài khoản chính thì không gửi. Tài khoản phải thuộc đúng provider của model đang gửi.
    final pendingAccount = _pendingAccountId?.trim() ?? '';
    final newChatAccountId =
        (isNewChat &&
            pendingAccount.isNotEmpty &&
            modelSupportsAccount(effectiveModel) &&
            _accountFitsModel(pendingAccount, effectiveModel))
        ? pendingAccount
        : '';

    final newChatPmMode = isNewChat && _pendingPmMode;

    final now = DateTime.now();
    final outgoing = OutgoingMessage(
      id: clientMessageId,
      text: promptText,
      images: images,
      targetKey: targetKey,
      projectPath: targetProjectPath,
      model: effectiveModel,
      agentName: _selectedAgent,
      createdAt: now,
      afterStepKey: !isNewChat && openConv != null && openConv.steps.isNotEmpty
          ? stepKey(openConv.steps.last)
          : '',
      draftId: isNewChat ? draftId : '',
      serverAddress: _serverAddress,
      agyAccountId: newChatAccountId,
      pmMode: newChatPmMode,
    );

    _sendDispatchBusy = true;
    setState(() {
      _isSendingPrompt = true;
      _outgoingState = startOutgoing(_outgoingState, outgoing);
      if (isNewChat) {
        _pendingNewByDraft[draftId] = PendingNewConversation(
          draftId: draftId,
          clientMessageId: clientMessageId,
          createdAt: now,
          serverAddress: _serverAddress,
          projectPath: targetProjectPath,
          model: effectiveModel,
          agentName: _selectedAgent,
          status: ChatSendStatus.pending,
        );
      }
    });
    if (isNewChat) {
      unawaited(_persistPendingNewConversations());
    }

    late final ChatSendResult result;
    try {
      result = await _dispatchPrompt(
        prompt: promptText,
        projectPath: targetProjectPath,
        conversationId: targetConvId,
        model: effectiveModel,
        images: images,
        agentName: _selectedAgent,
        clientMessageId: clientMessageId,
        accountId: newChatAccountId,
        pmMode: newChatPmMode,
      );
    } finally {
      _sendDispatchBusy = false;
      if (mounted) {
        setState(() => _isSendingPrompt = false);
      }
    }

    if (!mounted) return;
    if (isNewChat &&
        result.ok &&
        result.conversationId.isNotEmpty &&
        newChatAccountId.isNotEmpty) {
      // Biết sẵn tài khoản của hội thoại vừa tạo, khỏi hỏi máy chủ
      _convAccount[result.conversationId] = newChatAccountId;
    }
    _applySendOrStatusResult(
      result,
      clientMessageId: clientMessageId,
      draftId: isNewChat ? draftId : null,
      model: effectiveModel,
      sourceConvId: targetConvId,
      allowAutoFollowupLookup: true,
    );
  }

  /// Hợp nhất kết quả từ `POST /api/chat/send`, `POST /api/chat/handoff`, retry và
  /// `GET /api/chat/message-status` theo đúng `clientMessageId`.
  ///
  /// - `accepted`: giữ widget tạm bên phía user ở trạng thái `sent` cho tới khi nhận
  ///   bước người dùng tương ứng, mở room mới nếu là tin đầu và người dùng chưa chuyển màn.
  /// - `failed`: chỉ giữ widget lỗi kèm nội dung/ảnh và nút "Thử lại" dùng lại cùng `clientMessageId`.
  /// - `pending` / `unknown`: gỡ widget tạm khỏi danh sách chat, hiện trạng thái đối soát ngoài danh sách.
  void _applySendOrStatusResult(
    ChatSendResult result, {
    required String clientMessageId,
    required String? draftId,
    required String model,
    required String sourceConvId,
    required bool allowAutoFollowupLookup,
  }) {
    if (!mounted) return;
    final roomId = result.effectiveRoomId;
    String? roomToOpen;
    var persistPending = false;
    var shouldRequestSidebarSync = false;
    var shouldReconcileLocal = false;
    var shouldTriggerLookup = false;

    setState(() {
      _outgoingState = settleOutgoingByResult(
        _outgoingState,
        result,
        clientMessageId: clientMessageId,
      );
      if (result.isAccepted) {
        final effectiveRoom = roomId.isNotEmpty ? roomId : sourceConvId;
        if (effectiveRoom.isNotEmpty) {
          final currentSync = _syncController.state;
          final syncRoom =
              currentSync.rootId ?? currentSync.requestedConversationId;
          if (syncRoom == effectiveRoom ||
              currentSync.requestedConversationId == effectiveRoom) {
            final (reconciled, pendingChanged) = _reconcileOutgoing(
              currentSync,
              false,
            );
            _outgoingState = reconciled;
            if (pendingChanged) persistPending = true;
          }
        }
      }

      if (draftId != null && draftId.isNotEmpty) {
        final existingPending = _pendingNewByDraft[draftId];
        final resolved = resolvePendingNewConversation(
          pending: existingPending,
          result: result,
        );
        if (result.isAccepted && roomId.isNotEmpty) {
          _pendingNewByDraft.remove(draftId);
          persistPending = true;
          shouldRequestSidebarSync = true;
          if (result.source.isNotEmpty) {
            _sourceByConversation[roomId] = result.source;
          }
          if (model.isNotEmpty) {
            _modelBySession[roomId] = model;
          }
          final stillOnDraft =
              _isNewConversationMode && _currentDraftId == draftId;
          if (stillOnDraft) {
            _isNewConversationMode = false;
            _selectedSessionId = roomId;
            _syncDefaultSelections();
            roomToOpen = roomId;
          }
        } else if (result.isDefinitiveFailure) {
          if (_pendingNewByDraft.remove(draftId) != null) {
            persistPending = true;
          }
        } else if (resolved != null) {
          _pendingNewByDraft[draftId] = resolved;
          persistPending = true;
          if (allowAutoFollowupLookup &&
              (result.status == ChatSendStatus.pending ||
                  result.isWaitingForRoomId)) {
            shouldTriggerLookup = true;
          }
        }
      } else {
        if (result.isAccepted) {
          if (roomId.isNotEmpty && result.source.isNotEmpty) {
            _sourceByConversation[roomId] = result.source;
          }
          if (roomId.isNotEmpty && model.isNotEmpty) {
            _modelBySession[roomId] = model;
          }
          if (roomId.isNotEmpty &&
              sourceConvId.isNotEmpty &&
              roomId != sourceConvId &&
              !_isNewConversationMode &&
              _selectedSessionId == sourceConvId) {
            _selectedSessionId = roomId;
            _syncDefaultSelections();
            roomToOpen = roomId;
          } else if (sourceConvId.isNotEmpty) {
            shouldReconcileLocal = true;
          }
          shouldRequestSidebarSync = true;
        } else if (allowAutoFollowupLookup &&
            result.status == ChatSendStatus.pending) {
          shouldTriggerLookup = true;
        }
      }
    });

    if (persistPending) {
      unawaited(_persistPendingNewConversations());
    }
    if (roomToOpen != null) {
      final seed = _sessions.where((s) => s.id == roomToOpen).firstOrNull;
      unawaited(
        _syncController.openConversation(roomToOpen!, seedSummary: seed),
      );
    } else if (shouldReconcileLocal) {
      unawaited(_syncController.reconcile());
    }
    if (shouldRequestSidebarSync) {
      _sessionsRepo.requestSync();
    }
    if (result.isDefinitiveFailure) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            result.error.isNotEmpty
                ? 'Không thể gửi tin nhắn tới Agent: ${result.error}'
                : 'Không thể gửi tin nhắn tới Agent',
          ),
          backgroundColor: context.scheme.error,
        ),
      );
    }
    if (shouldTriggerLookup) {
      unawaited(_lookupMessageStatus(clientMessageId));
    }
  }

  /// Tra cứu một lần qua `GET /api/chat/message-status?clientMessageId=...` (không polling).
  Future<void> _lookupMessageStatus(String clientMessageId) async {
    final cmid = clientMessageId.trim();
    if (cmid.isEmpty || _checkingStatusIds.contains(cmid)) return;
    PendingNewConversation? pendingDraft;
    for (final entry in _pendingNewByDraft.values) {
      if (entry.matchesClientMessageId(cmid)) {
        pendingDraft = entry;
        break;
      }
    }
    final rec = _outgoingState.unconfirmedById[cmid];
    if (pendingDraft == null && rec == null) return;

    setState(() => _checkingStatusIds.add(cmid));
    late final ChatSendResult result;
    try {
      result = await _chatRepo.fetchMessageStatus(
        address: _serverAddress,
        clientMessageId: cmid,
      );
    } finally {
      if (mounted) {
        setState(() => _checkingStatusIds.remove(cmid));
      }
    }
    if (!mounted) return;
    _applySendOrStatusResult(
      result,
      clientMessageId: cmid,
      draftId:
          pendingDraft?.draftId ??
          (rec != null && rec.draftId.isNotEmpty ? rec.draftId : null),
      model: pendingDraft?.model ?? rec?.message.model ?? '',
      sourceConvId: rec?.message.effectiveRoomId ?? '',
      allowAutoFollowupLookup: false,
    );
  }

  Future<void> _reconcileAllUnconfirmedMessages() async {
    final ids = <String>{
      for (final p in _pendingNewByDraft.values)
        if (p.needsStatusLookup) p.clientMessageId,
      ..._outgoingState.unconfirmedById.keys,
    };
    for (final id in ids) {
      unawaited(_lookupMessageStatus(id));
    }
  }

  /// Lưu mã chờ của tin đầu theo máy chủ & bản nháp để phục hồi đối soát sau khi app khởi động lại.
  Future<void> _persistPendingNewConversations() async {
    final normalizedSelf = normalizeBaseUrl(_serverAddress);
    final cutoff = DateTime.now().subtract(_pendingNewMaxAge);
    final raw = await LocalConfigStore.readJson(_pendingNewStorageFile);
    final kept = <Map<String, dynamic>>[];
    final rawItems = raw['items'];
    if (rawItems is List) {
      for (final item in rawItems) {
        if (item is! Map) continue;
        final parsed = PendingNewConversation.fromJson(
          Map<String, dynamic>.from(item),
        );
        if (parsed.clientMessageId.isEmpty ||
            parsed.createdAt.isBefore(cutoff)) {
          continue;
        }
        if (normalizeBaseUrl(parsed.serverAddress) != normalizedSelf) {
          kept.add(parsed.toJson());
        }
      }
    }
    for (final pending in _pendingNewByDraft.values) {
      if (pending.clientMessageId.isEmpty ||
          pending.createdAt.isBefore(cutoff)) {
        continue;
      }
      kept.add(pending.toJson());
    }
    await LocalConfigStore.writeJson(_pendingNewStorageFile, {'items': kept});
  }

  /// Phục hồi các mã tin đầu đang chờ của máy chủ hiện tại sau khi khởi động lại app và tra cứu một lần.
  Future<void> _restorePendingNewConversations() async {
    final normalizedSelf = normalizeBaseUrl(_serverAddress);
    final cutoff = DateTime.now().subtract(_pendingNewMaxAge);
    final raw = await LocalConfigStore.readJson(_pendingNewStorageFile);
    final rawItems = raw['items'];
    if (rawItems is! List || !mounted) return;
    final restored = <PendingNewConversation>[];
    for (final item in rawItems) {
      if (item is! Map) continue;
      final parsed = PendingNewConversation.fromJson(
        Map<String, dynamic>.from(item),
      );
      if (parsed.clientMessageId.isEmpty ||
          parsed.draftId.isEmpty ||
          parsed.createdAt.isBefore(cutoff)) {
        continue;
      }
      if (normalizeBaseUrl(parsed.serverAddress) == normalizedSelf &&
          parsed.needsStatusLookup) {
        restored.add(parsed);
      }
    }
    if (restored.isEmpty || !mounted) return;
    setState(() {
      for (final p in restored) {
        _pendingNewByDraft.putIfAbsent(p.draftId, () => p);
      }
    });
    for (final p in restored) {
      unawaited(_lookupMessageStatus(p.clientMessageId));
    }
  }

  /// Gửi lại tin lỗi xác định với CÙNG `clientMessageId`, nội dung và ảnh.
  /// Khi máy chủ xác nhận `accepted`, chuyển sang trạng thái đã gửi chờ đồng bộ.
  Future<void> _retryOutgoing(OutgoingMessage failed) async {
    if (_sendDispatchBusy || _outgoingState.isBlockedFromSubmit(failed.id)) {
      return;
    }
    final isNewChat = failed.draftId.isNotEmpty;
    final convId = isNewChat
        ? ''
        : (failed.effectiveRoomId.isNotEmpty
              ? failed.effectiveRoomId
              : failed.targetKey);
    if (!_canSubmitChatPrompt(isNewChat: isNewChat, targetConvId: convId)) {
      return;
    }

    _sendDispatchBusy = true;
    setState(() {
      _isSendingPrompt = true;
      final steps = _openConversationExact?.steps;
      _outgoingState = retryOutgoing(
        _outgoingState,
        failed.id,
        afterStepKey: !isNewChat && steps != null && steps.isNotEmpty
            ? stepKey(steps.last)
            : '',
      );
      if (isNewChat) {
        _pendingNewByDraft[failed.draftId] = PendingNewConversation(
          draftId: failed.draftId,
          clientMessageId: failed.id,
          createdAt: failed.createdAt,
          serverAddress: _serverAddress,
          projectPath: failed.projectPath,
          model: failed.model,
          agentName: failed.agentName,
          status: ChatSendStatus.pending,
        );
      }
    });
    if (isNewChat) {
      unawaited(_persistPendingNewConversations());
    }

    late final ChatSendResult result;
    try {
      result = await _dispatchPrompt(
        prompt: failed.text,
        projectPath: failed.projectPath,
        conversationId: convId,
        model: failed.model,
        images: failed.images,
        agentName: failed.agentName,
        clientMessageId: failed.id,
        accountId: failed.agyAccountId,
        pmMode: failed.pmMode,
      );
    } finally {
      _sendDispatchBusy = false;
      if (mounted) {
        setState(() => _isSendingPrompt = false);
      }
    }

    if (!mounted) return;
    _applySendOrStatusResult(
      result,
      clientMessageId: failed.id,
      draftId: isNewChat ? failed.draftId : null,
      model: failed.model,
      sourceConvId: convId,
      allowAutoFollowupLookup: true,
    );
  }

  /// Huỷ tin lỗi xác định (không gửi nữa).
  void _cancelOutgoing(OutgoingMessage failed) {
    setState(() {
      _outgoingState = cancelOutgoing(_outgoingState, failed.id);
    });
  }

  /// Model gửi vào một conversation có sẵn: model đã dùng gần nhất, không hợp lệ thì mặc định của provider
  String _modelForConversation(ConversationSession s) {
    final candidate = _modelBySession[s.id] ?? s.selectedModel;
    if (candidate.isNotEmpty && _availableModels.contains(candidate)) {
      return candidate;
    }
    return _defaultModelFor(s.source.isNotEmpty ? s.source : 'agy');
  }

  /// Chia sẻ lịch sử của conversation đang mở, từ bước [stepIndex] tới tin mới nhất:
  /// tạo link `/api/session/share`, cho chọn conversation đích (có sẵn hoặc mới), rồi gửi prompt.
  Future<void> _shareFromStep(int stepIndex) async {
    final source = _openConversationExact;
    if (source == null) return;
    final address = _serverAddress;
    final url = buildShareUrl(
      baseUrl: normalizeBaseUrl(address),
      sessionId: source.id,
      fromStep: stepIndex,
    );
    bool sameProject(ConversationSession s) => source.projectPath.isNotEmpty
        ? s.projectPath == source.projectPath
        : s.projectName == source.projectName;
    final targets = _sessions
        .where((s) => s.id != source.id && sameProject(s))
        .toList();

    final req = await showShareHistorySheet(
      context: context,
      shareUrl: url,
      fromStep: stepIndex,
      loadFirstPage: () => _sessionsRepo.fetchSessionSharePage(
        address: address,
        sessionId: source.id,
        fromStep: stepIndex,
      ),
      conversations: [
        for (final s in targets)
          ShareTargetConversation(
            id: s.id,
            title: s.title,
            model: _modelForConversation(s),
          ),
      ],
      availableModels: _availableModels,
      modelLabels: _modelLabels,
      effortLevels: _effortLevels,
      defaultModel: _modelForConversation(source),
    );
    if (req == null || !mounted) return;

    if (req.conversationId.isEmpty) {
      // Không có trong danh sách project thì dựng từ conversation nguồn, để lượt mới vẫn đúng project
      final project =
          _projects.where((p) => p.path == source.projectPath).firstOrNull ??
          ProjectWorkspace(
            id: source.projectName,
            name: source.projectName,
            path: source.projectPath,
            sessionCount: 1,
            runningCount: 0,
          );
      _startNewConversationInProject(project);
      setState(() => _selectedModel = req.model);
    } else {
      final target = _sessions
          .where((s) => s.id == req.conversationId)
          .firstOrNull;
      if (target == null) return;
      _selectConversation(target);
      await _syncController.openConversation(target.id, seedSummary: target);
      if (!mounted || _selectedSessionId != target.id) return;
    }
    await _handleSendPrompt(req.prompt, const [], model: req.model);
  }

  PendingRetry? _pendingRetryFor(String? conversationId) {
    if (conversationId == null) return null;
    for (final r in _pendingRetries) {
      if (r.conversationId == conversationId) return r;
    }
    return null;
  }

  /// Hẹn giờ gửi [prompt] vào conversation đang mở. Dùng đúng project và model đang chọn trên khung chat.
  Future<({bool ok, String message})> _scheduleSend(
    String prompt,
    int delaySeconds,
  ) async {
    final openConv = _openConversationExact;
    final targetConvId = _isNewConversationMode
        ? ''
        : (_selectedSessionId ?? '');
    if (targetConvId.isEmpty) {
      return (ok: false, message: 'Mở một conversation trước khi hẹn giờ gửi');
    }
    if (!_canMutateConversation(targetConvId)) {
      return (
        ok: false,
        message:
            _computeSyncBlockedReason() ??
            'Hội thoại đang đồng bộ, vui lòng chờ.',
      );
    }
    final projectPath = (openConv != null && openConv.projectPath.isNotEmpty)
        ? openConv.projectPath
        : (_activeChatProject?.path ?? _serverWorkspaceRoot);
    // Hiện trạng thái "đang đặt lịch" ngay; lịch chỉ vào danh sách khi máy chủ xác nhận
    setState(() => _schedulingConversationIds.add(targetConvId));
    late final ({bool ok, String message, ScheduledSend? item}) result;
    try {
      result = await _interactionsRepo.scheduleSend(
        address: _serverAddress,
        conversationId: targetConvId,
        projectPath: projectPath,
        model: _effectiveModel,
        agentName: _selectedAgent,
        prompt: prompt,
        delaySeconds: delaySeconds,
      );
    } finally {
      if (mounted) {
        setState(() => _schedulingConversationIds.remove(targetConvId));
      }
    }
    final item = result.item;
    if (result.ok && item != null && mounted) {
      setState(() {
        if (!_pendingSchedules.any((s) => s.id == item.id)) {
          _pendingSchedules = [..._pendingSchedules, item];
        }
      });
    }
    if (mounted) {
      await _refreshRetryState(conversationId: targetConvId);
      unawaited(_syncController.reconcile());
    }
    return (ok: result.ok, message: result.message);
  }

  /// Hẹn gửi lại lượt bị giới hạn của conversation đang mở
  Future<({bool ok, String message})> _confirmRetryDecision(
    bool autoRetry,
  ) async {
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty) {
      return (ok: false, message: 'Chưa mở conversation');
    }
    if (!_canMutateConversation(cid)) {
      return (
        ok: false,
        message:
            _computeSyncBlockedReason() ??
            'Hội thoại đang đồng bộ, vui lòng chờ.',
      );
    }
    if (_decisionBusyConversations.contains(cid)) {
      return (ok: false, message: 'Đang xử lý, vui lòng chờ');
    }
    setState(() => _decisionBusyConversations.add(cid));
    final result = await _interactionsRepo.confirmRetryDecision(
      address: _serverAddress,
      conversationId: cid,
      autoRetry: autoRetry,
    );
    if (!mounted) return (ok: result.ok, message: result.message);
    _retryEpoch++;
    setState(() {
      _decisionBusyConversations.remove(cid);
      if (result.ok) {
        _pendingRetryDecisions = _pendingRetryDecisions
            .where((d) => d.conversationId != cid)
            .toList();
        final pending = result.pending;
        if (pending != null) {
          _pendingRetries = [
            ..._pendingRetries.where((r) => r.conversationId != cid),
            _keepStart(pending),
          ];
        }
      }
    });
    // Đối soát GET sau thao tác (kể cả khi lỗi) để luôn hiện đúng trạng thái thật
    await _refreshRetryState(conversationId: cid);
    unawaited(_syncController.reconcile());
    return (ok: result.ok, message: result.message);
  }

  /// Bỏ qua quyết định chờ xác nhận của conversation đang mở
  Future<void> _dismissRetryDecision() async {
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty || !_canMutateConversation(cid)) return;
    if (_decisionBusyConversations.contains(cid)) return;
    setState(() => _decisionBusyConversations.add(cid));
    await _interactionsRepo.dismissRetryDecision(
      address: _serverAddress,
      conversationId: cid,
    );
    if (!mounted) return;
    _retryEpoch++;
    setState(() {
      _decisionBusyConversations.remove(cid);
      _pendingRetryDecisions = _pendingRetryDecisions
          .where((d) => d.conversationId != cid)
          .toList();
    });
    await _refreshRetryState(conversationId: cid);
    unawaited(_syncController.reconcile());
  }

  /// Hủy một tin đã hẹn giờ. Trả về false nếu đã gửi hoặc đã hủy.
  Future<bool> _cancelSchedule(String id) async {
    final cid = _selectedSessionId;
    if (cid == null || !_canMutateConversation(cid)) return false;
    if (_cancellingScheduleIds.contains(id)) return false;
    setState(() => _cancellingScheduleIds.add(id));
    final ok = await _interactionsRepo.cancelScheduledSend(
      address: _serverAddress,
      id: id,
    );
    if (!mounted) return ok;
    setState(() {
      _cancellingScheduleIds.remove(id);
      // Chỉ bỏ khỏi danh sách khi máy chủ xác nhận đã hủy
      if (ok) {
        _pendingSchedules = _pendingSchedules.where((s) => s.id != id).toList();
      }
    });
    await _refreshRetryState(conversationId: cid);
    unawaited(_syncController.reconcile());
    if (!ok && mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: const Text('Không hủy được lịch hẹn (có thể đã gửi)'),
          backgroundColor: context.scheme.error,
        ),
      );
    }
    return ok;
  }

  /// Gửi ngay lịch tự gửi lại đang chờ. Lỗi (không còn lịch, đang tính giờ...) trả về để giao diện hiện.
  Future<({bool ok, String message})> _sendRetryNow(
    String conversationId,
  ) async {
    if (!_canMutateConversation(conversationId)) {
      return (
        ok: false,
        message:
            _computeSyncBlockedReason() ??
            'Hội thoại đang đồng bộ, vui lòng chờ.',
      );
    }
    final result = await _interactionsRepo.sendRetryNow(
      address: _serverAddress,
      conversationId: conversationId,
    );
    if (mounted) {
      _retryEpoch++;
      // Đến lượt gửi: máy chủ báo trạng thái "đang gửi lại" qua đối soát
      await _refreshRetryState(conversationId: conversationId);
      unawaited(_syncController.reconcile());
    }
    return result;
  }

  Future<void> _cancelRetry(String conversationId) async {
    if (!_canMutateConversation(conversationId)) return;
    if (_cancellingRetryConversations.contains(conversationId)) return;
    setState(() => _cancellingRetryConversations.add(conversationId));
    final ok = await _interactionsRepo.cancelRetry(
      address: _serverAddress,
      conversationId: conversationId,
    );
    if (!mounted) return;
    _retryEpoch++;
    setState(() {
      _cancellingRetryConversations.remove(conversationId);
      if (ok) {
        // Máy chủ đã xác nhận hủy: bỏ đếm ngược (thanh thu gọn có animation)
        _pendingRetries = _pendingRetries
            .where((r) => r.conversationId != conversationId)
            .toList();
      }
    });
    // Đối soát với máy chủ: đó là nguồn đúng, kể cả khi lịch đã được gửi trước đó
    await _refreshRetryState(conversationId: conversationId);
    unawaited(_syncController.reconcile());
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Không hủy được lịch: có thể lịch vừa được gửi'),
          backgroundColor: context.scheme.error,
        ),
      );
    }
  }

  /// Trả lời yêu cầu quyền dùng tool của Claude. Máy chủ xác nhận bằng cách xóa yêu cầu khỏi luồng stream
  /// (thẻ tự biến mất); đối soát lại room sau đó.
  Future<String?> _handleAnswerPermission(String requestId, bool allow) async {
    final cid = _selectedSessionId ?? '';
    if (cid.isEmpty) return 'Chưa chọn cuộc hội thoại';
    if (!_canMutateConversation(cid)) {
      return _computeSyncBlockedReason() ??
          'Hội thoại đang đồng bộ, vui lòng chờ.';
    }
    final error = await _chatRepo.answerRemotePermission(
      address: _serverAddress,
      conversationId: cid,
      requestId: requestId,
      allow: allow,
    );
    unawaited(_syncController.reconcile());
    return error;
  }

  /// Quyết định kế hoạch (`ExitPlanMode`) của Claude: duyệt, góp ý (ở lại plan mode) hoặc hủy
  Future<String?> _handleAnswerPlan(
    String requestId,
    PlanDecision decision,
    String feedback,
  ) async {
    final cid = _selectedSessionId ?? '';
    if (cid.isEmpty) return 'Chưa chọn cuộc hội thoại';
    if (!_canMutateConversation(cid)) {
      return _computeSyncBlockedReason() ??
          'Hội thoại đang đồng bộ, vui lòng chờ.';
    }
    final wire = switch (decision) {
      PlanDecision.approve => 'approve',
      PlanDecision.feedback => 'feedback',
      PlanDecision.cancel => 'cancel',
    };
    final error = await _chatRepo.answerRemotePlan(
      address: _serverAddress,
      conversationId: cid,
      requestId: requestId,
      decision: wire,
      feedback: feedback,
    );
    unawaited(_syncController.reconcile());
    return error;
  }

  Future<void> _handleStopTurn() async {
    final cid = _selectedSessionId ?? '';
    if (cid.isEmpty || !_canMutateConversation(cid)) return;
    await _chatRepo.stopRemoteChatTurn(
      address: _serverAddress,
      conversationId: cid,
    );
    unawaited(_syncController.reconcile());
  }

  Future<void> _handleApprovePlan(PlanArtifactInfo plan) async {
    final active = _activeSession;
    if (active == null || !_canMutateConversation(active.id)) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            ThrottledSpinner(
              size: 14,
              strokeWidth: 2,
              color: context.scheme.onPrimary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Đang phê duyệt kế hoạch [${plan.fileName}] và khởi chạy...',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          ],
        ),
        duration: const Duration(seconds: 2),
      ),
    );

    final res = await _interactionsRepo.submitPlanAction(
      address: _serverAddress,
      conversationId: active.id,
      fileName: plan.fileName,
      action: 'approve',
      model: _selectedModel,
    );

    if (!mounted) return;

    if (res.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '✅ Kế hoạch [${plan.fileName}] đã được duyệt thành công! Các Agent đang thực thi.',
          ),
          backgroundColor: context.status.success,
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Không thể duyệt kế hoạch: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
    await _syncController.reconcile();
  }

  Future<void> _handleRejectPlan(PlanArtifactInfo plan, String feedback) async {
    final active = _activeSession;
    if (active == null || !_canMutateConversation(active.id)) return;

    final res = await _interactionsRepo.submitPlanAction(
      address: _serverAddress,
      conversationId: active.id,
      fileName: plan.fileName,
      action: 'reject',
      feedback: feedback,
      model: _selectedModel,
    );

    if (!mounted) return;

    if (res.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '📝 Đã gửi yêu cầu chỉnh sửa cho kế hoạch [${plan.fileName}]. AI sẽ cập nhật lại.',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Gửi phản hồi thất bại: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
    await _syncController.reconcile();
  }

  Future<void> _handleCancelPlan(PlanArtifactInfo plan) async {
    final active = _activeSession;
    if (active == null || !_canMutateConversation(active.id)) return;

    final res = await _interactionsRepo.submitPlanAction(
      address: _serverAddress,
      conversationId: active.id,
      fileName: plan.fileName,
      action: 'cancel',
      model: _selectedModel,
    );

    if (!mounted) return;

    if (res.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('🛑 Đã hủy kế hoạch [${plan.fileName}].'),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Không thể hủy kế hoạch: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
    await _syncController.reconcile();
  }

  Future<GitPushResponse> _handleGitPush(
    String projectPath,
    String branch,
  ) async {
    return _projectsRepo.gitPush(
      address: _serverAddress,
      projectPath: projectPath,
      branch: branch,
    );
  }

  /// Tài khoản Claude sandbox của hội thoại đang mở (null = Main). Chỉ khi model là Claude Code;
  /// chat mới dùng lựa chọn của bản nháp, chat có sẵn dùng tài khoản hiệu lực của hội thoại.
  String? get _claudeExtensionsAccountId {
    if (_isNewConversationMode) {
      if (_sourceFromModel(splitModelAccount(_selectedModel).base) !=
          'claude-cli') {
        return null;
      }
      final account = _pendingAccountId;
      return (account == null || account.isEmpty) ? null : account;
    }
    final id = _selectedSessionId;
    if (id == null || id.isEmpty || _sourceOfConversation(id) != 'claude-cli') {
      return null;
    }
    final account = _effectiveConvAccount(id);
    return account.isEmpty ? null : account;
  }

  Future<List<CustomAgentSpec>?> _handleFetchClaudeExtensions(
    String projectPath,
  ) {
    return _projectsRepo.fetchClaudeExtensions(
      address: _serverAddress,
      projectPath: projectPath,
      accountId: _claudeExtensionsAccountId,
    );
  }

  Future<List<CustomAgentSpec>?> _handleFetchMcpTools() {
    return _projectsRepo.fetchMcpTools(address: _serverAddress);
  }

  Future<bool?> _handleLoadOlderHistory() async {
    final sid = _selectedSessionId;
    if (_isNewConversationMode || sid == null || sid.isEmpty) return false;
    await _syncController.loadOlderSteps(limit: 50);
    if (!mounted) return null;
    final state = _syncController.state;
    if (state.olderStepsError != null) return null;
    return state.hasMoreOlderSteps;
  }

  /// Conversation để đo context: không có khi đang soạn conversation mới (chưa có lịch sử để đo).
  String? get _contextTargetId {
    if (_isNewConversationMode) return null;
    final sid = _selectedSessionId;
    return (sid == null || sid.isEmpty) ? null : sid;
  }

  /// Khóa làm mới: đổi khi lượt vừa xong (không đổi trong lúc đang chạy), để tải lại mà không polling.
  Object? get _contextRefreshKey {
    final s = _activeSession;
    if (s == null || s.status == AgentStatus.running) return null;
    return '${s.id}|${s.updatedAt.microsecondsSinceEpoch}';
  }

  /// Desktop: bật/tắt cột bên phải (tự đóng cột Quota nếu đang mở). Mobile: đẩy màn hình riêng.
  void _toggleContextUsage() {
    if (MediaQuery.sizeOf(context).width < 760) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ContextUsageScreen(
            serverAddress: _serverAddress,
            conversationId: _contextTargetId,
          ),
        ),
      );
      return;
    }
    setState(() {
      _showContextPanel = !_showContextPanel;
      if (_showContextPanel) _showQuotaPanel = false;
    });
  }

  /// Desktop: bật/tắt cột Quota bên phải (tự đóng cột Cửa sổ ngữ cảnh nếu đang mở). Mobile: đẩy màn hình riêng.
  void _toggleQuotaOverview() {
    if (MediaQuery.sizeOf(context).width < 760) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => QuotaOverviewScreen(serverAddress: _serverAddress),
        ),
      );
      return;
    }
    setState(() {
      _showQuotaPanel = !_showQuotaPanel;
      if (_showQuotaPanel) _showContextPanel = false;
    });
  }

  void _openAgentMapScreen() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AgentMapScreen(
          sessionReader: () => _activeSession,
          sessionListenable: _syncController,
        ),
      ),
    );
  }

  /// Sơ đồ của một lượt trả lời: chỉ các sub-agent được gọi trong khoảng [span] của lượt.
  /// Đọc lại session mỗi lần vẽ nên lượt hiện tại vẫn cập nhật khi sub-agent chạy.
  void _openTurnAgentMap(TurnSpan span) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AgentMapScreen(
          sessionListenable: _syncController,
          sessionReader: () {
            final session = _activeSession;
            if (session == null) return null;
            return session.copyWith(
              subagentLanes: lanesForTurn(session.subagentLanes, span),
            );
          },
        ),
      ),
    );
  }

  void _startNewConversationInProject(ProjectWorkspace? project) {
    _closeNonSplitPanelPages();
    _syncController.enterNewConversation();
    setState(() {
      _isNewConversationMode = true;
      _selectedSessionId = null;
      _currentDraftId = newDraftId();
      _pendingAIQuestions = [];
      _pendingClaudeInteraction = null;
      if (project != null) {
        _activeChatProject = project;
      }
      _syncDefaultSelections();
    });
    _syncExploreTarget();
  }

  void _openServerFileBrowser({int initialTab = 0}) {
    final activeSession = _activeSession;
    final initialDir =
        _activeChatProject?.path ??
        activeSession?.projectPath ??
        _serverWorkspaceRoot;
    final totals = _activeProjectTokenTotals();

    ServerFileBrowserSheet.show(
      context,
      initialPath: initialDir,
      workspaceRoot: _serverWorkspaceRoot,
      homeDir: _serverHomeDir,
      projects: _projects,
      sessionFiles: activeSession?.filesTouched ?? const [],
      initialTab: initialTab,
      projectTotalInputTokens: totals.input,
      projectTotalOutputTokens: totals.output,
      initialGitStatus: _activeGitStatusPath == initialDir
          ? _activeGitStatus
          : null,
      onGitCommitted: () {
        unawaited(_refreshActiveGitStatus(force: true));
      },
    );
  }

  void _inspectFileChange(String filePath, GroupedFileChange? change) {
    ServerFileBrowserSheet.showFilePreviewAndDiff(
      context,
      filePath: filePath,
      groupedChange: change,
      onDownloadFile: _downloadFileDirectly,
    );
  }

  void _openActiveGitHistory() {
    final project = _activeChatProject;
    final path =
        project?.path ?? _activeSession?.projectPath ?? _serverWorkspaceRoot;
    final name = project?.name ?? _activeSession?.projectName;

    ProjectGitHistorySheet.show(context, projectPath: path, projectName: name);
  }

  void _openGitHistorySheet(ProjectWorkspace project) {
    ProjectGitHistorySheet.show(
      context,
      projectPath: project.path,
      projectName: project.name,
    );
  }

  /// Theo dõi lượt của chat, để có thể hiện lại thao tác mở hoặc chia sẻ khi đã tải xong.
  Future<void> _downloadFileDirectly(String remotePath) async {
    final queue = AppDependencies.downloads;
    final key = (address: _serverAddress, hostId: 0, path: remotePath);
    if (queue.isBusy(key)) {
      _showDownloads();
      return;
    }
    final job = queue.enqueueServerFile(
      _serverFilesRepo,
      address: key.address,
      path: key.path,
    );
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('Đã thêm ${job.name} vào hàng đợi tải xuống'),
        action: SnackBarAction(label: 'Xem tiến độ', onPressed: _showDownloads),
      ),
    );
    final result = await job.done;
    if (!mounted || key.address != _serverAddress) return;
    if (result.ok) {
      setState(() {
        _lastDownloadedFile = (path: result.savedPath, name: job.name);
      });
    }
  }

  void _showDownloads() {
    showDownloadQueue(
      context,
      AppDependencies.downloads,
      _serverFilesRepo,
      address: _serverAddress,
    );
  }

  Future<void> _showCreateProjectDialog(BuildContext context) async {
    final nameController = TextEditingController();
    final descController = TextEditingController();
    String selectedTemplate = 'standard';
    bool isCreating = false;
    String? validationError;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogContext, setModalState) {
            final colorScheme = Theme.of(dialogContext).colorScheme;
            final textTheme = Theme.of(dialogContext).textTheme;

            final projectName = nameController.text.trim();
            final targetPath = _serverWorkspaceRoot.isEmpty
                ? 'Chưa chọn thư mục project trong Khởi tạo'
                : joinServerPath(
                    _serverWorkspaceRoot,
                    projectName.isEmpty ? '<tên-project>' : projectName,
                  );

            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: colorScheme.primary.withAlpha(30),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.create_new_folder_rounded,
                      color: colorScheme.primary,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Tạo Project Mới',
                          style: textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text(
                          'Khởi tạo Workspace trong muop-ecosystem',
                          style: textTheme.labelSmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Tên Project
                      TextField(
                        controller: nameController,
                        autofocus: true,
                        decoration: InputDecoration(
                          labelText: 'Tên Project (Thư mục)',
                          hintText: 'muop-service-sample',
                          prefixIcon: const Icon(
                            Icons.folder_outlined,
                            size: 20,
                          ),
                          errorText: validationError,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          filled: true,
                          isDense: true,
                        ),
                        onChanged: (val) {
                          if (validationError != null) {
                            setModalState(() => validationError = null);
                          } else {
                            setModalState(() {});
                          }
                        },
                      ),
                      const SizedBox(height: 10),

                      // Đường dẫn xem trước
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHighest.withAlpha(
                            120,
                          ),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: colorScheme.outlineVariant.withAlpha(80),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.terminal_rounded,
                              size: 14,
                              color: colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                targetPath,
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),

                      // Chọn Template
                      Text(
                        'Loại dự án (Template):',
                        style: textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          ChoiceChip(
                            label: const Text('📦 Tiêu chuẩn (Standard)'),
                            selected: selectedTemplate == 'standard',
                            onSelected: (sel) {
                              if (sel) {
                                setModalState(
                                  () => selectedTemplate = 'standard',
                                );
                              }
                            },
                          ),
                          ChoiceChip(
                            label: const Text('🐹 Backend Go (Clean Arch)'),
                            selected: selectedTemplate == 'go',
                            onSelected: (sel) {
                              if (sel) {
                                setModalState(() => selectedTemplate = 'go');
                              }
                            },
                          ),
                          ChoiceChip(
                            label: const Text('📱 Frontend Flutter (M3)'),
                            selected: selectedTemplate == 'flutter',
                            onSelected: (sel) {
                              if (sel) {
                                setModalState(
                                  () => selectedTemplate = 'flutter',
                                );
                              }
                            },
                          ),
                          ChoiceChip(
                            label: const Text('📄 Trống (Empty)'),
                            selected: selectedTemplate == 'empty',
                            onSelected: (sel) {
                              if (sel) {
                                setModalState(() => selectedTemplate = 'empty');
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // Mô tả (tùy chọn)
                      TextField(
                        controller: descController,
                        maxLines: 2,
                        decoration: InputDecoration(
                          labelText: 'Mô tả dự án (Tùy chọn)',
                          hintText: 'Dự án backend xử lý nghiệp vụ đơn hàng & thanh toán',
                          alignLabelWithHint: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          filled: true,
                          isDense: true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isCreating ? null : () => Navigator.of(ctx).pop(),
                  child: const Text('Hủy'),
                ),
                FilledButton.icon(
                  onPressed: isCreating
                      ? null
                      : () async {
                          final name = nameController.text.trim();
                          if (name.isEmpty) {
                            setModalState(() {
                              validationError = 'Vui lòng nhập tên project';
                            });
                            return;
                          }

                          setModalState(() {
                            isCreating = true;
                            validationError = null;
                          });

                          final res = await _projectsRepo.createProject(
                            address: _serverAddress,
                            name: name,
                            template: selectedTemplate,
                            description: descController.text.trim(),
                          );

                          if (!mounted) return;

                          if (res.ok) {
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            final newProj =
                                res.project ??
                                ProjectWorkspace(
                                  id: name,
                                  name: name,
                                  path: joinServerPath(
                                    _serverWorkspaceRoot,
                                    name,
                                  ),
                                  sessionCount: 0,
                                  runningCount: 0,
                                );
                            setState(() {
                              if (!_projects.any(
                                (p) => p.name == newProj.name,
                              )) {
                                _projects = [..._projects, newProj];
                              }
                              _activeChatProject = newProj;
                              _startNewConversationInProject(newProj);
                            });
                            _sessionsRepo.requestSync();
                            if (mounted) {
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text('🎉 ${res.message}'),
                                  backgroundColor: this.context.status.success,
                                ),
                              );
                            }
                          } else {
                            setModalState(() {
                              isCreating = false;
                              validationError = res.error ?? res.message;
                            });
                          }
                        },
                  icon: isCreating
                      ? ThrottledSpinner(
                          size: 14,
                          strokeWidth: 2,
                          color: context.scheme.onPrimary,
                        )
                      : const Icon(Icons.add_circle_outline_rounded, size: 18),
                  label: Text(
                    isCreating ? 'Đang tạo...' : 'Tạo Project & Mở Chat',
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// Mở màn Cài đặt (máy chủ, thư mục project, tài khoản)
  Future<void> _openSettings() =>
      _openFromSidebar(context, const SettingsScreen());

  List<ConversationSession> get _filteredSessions {
    if (_searchQuery.isEmpty) return _sessions;
    final q = _searchQuery.toLowerCase();
    return _sessions.where((s) {
      return s.title.toLowerCase().contains(q) ||
          s.projectName.toLowerCase().contains(q) ||
          s.id.toLowerCase().contains(q);
    }).toList();
  }

  ConversationSession? get _activeSession {
    if (_isNewConversationMode) return null;
    final sid = _selectedSessionId;
    if (sid != null && sid.isNotEmpty) {
      final synced = _syncController.session;
      if (synced != null &&
          (synced.id == sid ||
              _syncController.rootId == sid ||
              _syncController.state.requestedConversationId == sid)) {
        return synced;
      }
      final fromList = _sessions.where((s) => s.id == sid).firstOrNull;
      if (fromList != null) return fromList;
    }
    return null;
  }

  ChatTurnStreamState? get _currentSessionStream {
    if (_isNewConversationMode) return null;
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty) return null;
    return _syncController.activeStream;
  }

  /// Lý do khóa đồng bộ/kết nối cho ChatView (dùng chung cho UI lẫn hàm thực thi).
  String? _computeSyncBlockedReason() {
    final updatingRestart =
        !_isSocketLive &&
        AppDependencies.update.statusFor(_serverAddress)?.isUpdating == true;
    if (updatingRestart) return 'Đang cập nhật máy chủ…';
    if (_isNewConversationMode) {
      if (!_isSocketLive) return 'Mất kết nối';
      final pending = _pendingNewByDraft[_currentDraftId];
      if (pending != null && pending.isWaitingForRoomId) {
        return pending.statusLabel;
      }
      return null;
    }
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty) {
      return _isSocketLive ? null : 'Mất kết nối';
    }
    return _syncController.blockedReason;
  }

  VoidCallback? _resolveRetrySyncCallback() {
    if (_isNewConversationMode) return null;
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty) return null;
    if (_syncController.canRetry) {
      return () => unawaited(_syncController.retrySync());
    }
    return null;
  }

  /// Trạng thái đối soát tin gửi chưa rõ (`pending`/`unknown`/chờ ID tin đầu) hiển thị ngoài danh sách chat.
  ({String? label, bool checking, VoidCallback? onRecheck})
  _outgoingStatusBannerInfo() {
    if (_isNewConversationMode) {
      final pending = _pendingNewByDraft[_currentDraftId];
      if (pending != null && pending.needsStatusLookup) {
        final checking = _checkingStatusIds.contains(pending.clientMessageId);
        return (
          label: pending.statusLabel,
          checking: checking,
          onRecheck: () =>
              unawaited(_lookupMessageStatus(pending.clientMessageId)),
        );
      }
    }
    final recs = _outgoingState.unconfirmedFor(_outgoingKeyForView);
    if (recs.isNotEmpty) {
      final latest = recs.last;
      final checking = _checkingStatusIds.contains(latest.id);
      return (
        label: latest.statusLabel,
        checking: checking,
        onRecheck: () => unawaited(_lookupMessageStatus(latest.id)),
      );
    }
    return (label: null, checking: false, onRecheck: null);
  }

  Widget _buildAIQuestionBanner(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      color: context.status.warning.withAlpha(36),
      child: Row(
        children: [
          Icon(Icons.help_outline, color: context.status.warning, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '❓ AI có ${_pendingAIQuestions.length} câu hỏi chờ trả lời',
                  style: TextStyle(
                    fontWeight: FontWeight.w500,
                    fontSize: 13,
                    color: context.status.warning,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _pendingAIQuestions.first.question,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: context.status.warning),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          ElevatedButton(
            onPressed: () {
              if (_pendingAIQuestions.isNotEmpty) {
                _showAIQuestionDialog(_pendingAIQuestions.first);
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: context.status.warning,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            ),
            child: Text(
              'Trả lời',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: context.scheme.onPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Phạm vi quota và model tương ứng: chỉ lấy theo model đang chọn ở chatbox,
  /// không phụ thuộc vào conversation hay lượt đang chạy.
  ({String scope, String model}) get _quotaTarget {
    final model = _effectiveModel;
    if (isOpencodeModelId(model)) {
      return (scope: kOpencodeProvider, model: model);
    }
    return resolveQuotaTarget(selectedModel: model);
  }

  String get _quotaScope => _quotaTarget.scope;

  /// Lấy quota đúng theo model đang chọn ở chatbox: Claude → `/api/quota/claude`,
  /// agy → `/api/quota/agy`, Codex → `/api/quota/codex`. `opencode` không có quota.
  /// Không kết nối được thì báo "không có dữ liệu", không giữ số cũ.
  Future<void> _refreshQuota() async {
    final scope = _quotaScope;
    if (scope == kOpencodeProvider) {
      if (mounted) {
        setState(() {
          _quotaReports[kOpencodeProvider] = const QuotaReport(
            provider: kOpencodeProvider,
            groups: [],
            error: 'Không có dữ liệu quota',
          );
        });
      }
      return;
    }
    final seq = ++_quotaRequestSeq;
    final address = _serverAddress;
    // Chưa có dữ liệu thì hiện trạng thái đang tải (đọc quota agy có thể mất khoảng 30 giây)
    if (mounted) {
      setState(() {
        for (final p
            in scope.isEmpty
                ? const [
                    kQuotaProviderAgy,
                    kQuotaProviderClaude,
                    kQuotaProviderCodex,
                  ]
                : [scope]) {
          _quotaReports.putIfAbsent(p, () => QuotaReport.loading(p));
        }
      });
    }
    if (scope.isEmpty) {
      final snapshot = await AppDependencies.quota.fetchAll(address);
      if (!mounted || seq != _quotaRequestSeq) return;
      setState(() {
        _quotaReports[kQuotaProviderAgy] =
            snapshot?.agy ??
            QuotaReport.missing(kQuotaProviderAgy, 'Không kết nối được server');
        _quotaReports[kQuotaProviderClaude] =
            snapshot?.claude ??
            QuotaReport.missing(
              kQuotaProviderClaude,
              'Không kết nối được server',
            );
        _quotaReports[kQuotaProviderCodex] =
            snapshot?.codex ??
            QuotaReport.missing(
              kQuotaProviderCodex,
              'Không kết nối được server',
            );
      });
    } else {
      final report = await AppDependencies.quota.fetchProvider(address, scope);
      if (!mounted || seq != _quotaRequestSeq) return;
      setState(() {
        _quotaReports[scope] =
            report ?? QuotaReport.missing(scope, 'Không kết nối được server');
      });
    }
  }

  /// Kiểm tra lại trạng thái xác minh tài khoản agy sau khi người dùng mở link xác minh trên trình duyệt.
  /// Đối soát lại quota từ máy chủ để chắc chắn giao diện khớp trạng thái thật (không chỉ dựa vào socket).
  Future<AgyVerificationRecheckResult> _recheckAgyVerification() async {
    final res = await recheckAgyVerification(_serverAddress);
    if (!mounted) return res;
    if (res.ok && res.verified) {
      unawaited(_syncController.reconcile());
    }
    await _refreshQuota();
    return res;
  }

  /// Đổi màn (chọn cuộc chat, cuộc chat mới, đổi provider) thì tải lại quota đúng phạm vi.
  /// Gọi trong build vì nhiều chỗ đổi session; việc tải được đẩy sang sau khung hình.
  void _ensureQuotaForScope() {
    final scope = _quotaScope;
    if (scope == _quotaFetchedScope) return;
    _quotaFetchedScope = scope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshQuota());
    });
  }

  @override
  Widget build(BuildContext context) {
    _ensureQuotaForScope();
    final colorScheme = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width;
    final isMobile = width < 760;
    final activeSession = _activeSession;

    final bool isChatWaitingOrDisconnected =
        (_isLoading && activeSession == null && !_isNewConversationMode) ||
        (!_isRemoteConnected && !_isSocketLive && activeSession == null);

    final Widget scaffoldBody;
    if (isMobile) {
      scaffoldBody = isChatWaitingOrDisconnected
          ? SafeArea(
              child: _buildMainColumn(
                context,
                activeSession,
                isMobile: true,
                content: _buildChatArea(context, activeSession),
              ),
            )
          : SafeArea(
              top: false,
              child: _buildChatArea(
                context,
                activeSession,
                floatingHeader: _buildFloatingGlassTopHeader(
                  context,
                  activeSession,
                  isMobile: true,
                ),
              ),
            );
    } else {
      final splitTools = ref.watch(splitToolsProvider);
      final activeTool = _panelPages.isEmpty ? null : _activePanelTool;
      final bool? panelSplitEnabled = activeTool == null
          ? null
          : splitTools.isEnabled(activeTool);
      scaffoldBody = PanelScope(
        open: _openPanel,
        close: _closeTopPanel,
        splitEnabled: panelSplitEnabled,
        sharedHeader: panelSplitEnabled == true,
        headerNotifier: _panelHeaderNotifier,
        onSplitChanged: activeTool == null
            ? null
            : (enabled) => ref
                  .read(splitToolsProvider.notifier)
                  .setToolEnabled(activeTool, enabled),
        child: SafeArea(
          child: _buildDesktopLayout(context, activeSession, width, splitTools),
        ),
      );
    }

    return Scaffold(
      key: _scaffoldKey,
      backgroundColor: colorScheme.surface,
      drawer: isMobile
          ? Drawer(
              width: 300,
              backgroundColor: colorScheme.surfaceContainerLow,
              child: SafeArea(
                child: RepaintBoundary(
                  child: _buildAntigravitySidebar(
                    context,
                    isMobileDrawer: true,
                  ),
                ),
              ),
            )
          : null,
      body: Column(
        children: [
          ProxyGlobalBanner(
            serverAddress: _serverAddress,
            onOpenProxySettings: () =>
                _openFromSidebar(context, const SettingsScreen(initialTab: 0)),
          ),
          Expanded(child: scaffoldBody),
        ],
      ),
    );
  }

  /// Mở SSH / Docker / Tiến trình / Màn hình từ sidebar.
  /// Desktop: vào vùng chính bên phải (chia đôi với chat nếu bật tuỳ biến). Mobile: push full-screen.
  /// Không dùng [openPanelPage] ở đây vì context của State nằm phía trên [PanelScope].
  Future<void> _openFromSidebar(
    BuildContext context,
    Widget page, {
    SplitToolKind? tool,
  }) {
    final desktop = MediaQuery.sizeOf(context).width >= 760;
    if (desktop) return _showPanel(page, replace: true, tool: tool);
    return Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
  }

  /// Mount một trang vào vùng chính desktop (không push route). [replace]: thay toàn bộ trang panel
  /// đang mở (bấm sidebar); không thì xếp thêm lên trên (trang mở từ trong một panel).
  Future<void> _showPanel(
    Widget page, {
    required bool replace,
    SplitToolKind? tool,
  }) {
    final entry = _PanelEntry(GlobalKey(), page);
    setState(() {
      if (replace) {
        _completeAndClearPanels();
        _activePanelTool = tool;
      }
      _panelPages.add(entry);
    });
    return entry.done.future;
  }

  /// Dùng cho [PanelScope.open]: mở trang lồng trong một panel
  Future<void> _openPanel(Widget page) => _showPanel(page, replace: false);

  /// Đóng trang panel trên cùng, quay về trang trước đó (hoặc chat)
  void _closeTopPanel() {
    if (_panelPages.isEmpty) return;
    final entry = _panelPages.removeLast();
    if (!entry.done.isCompleted) entry.done.complete();
    if (_panelPages.isEmpty) _activePanelTool = null;
    setState(() {});
  }

  void _completeAndClearPanels() {
    for (final e in _panelPages) {
      if (!e.done.isCompleted) e.done.complete();
    }
    _panelPages.clear();
    _activePanelTool = null;
  }

  bool get _isSplitPanelOpen {
    if (_panelPages.isEmpty || _activePanelTool == null) return false;
    return ref.read(splitToolsProvider).isEnabled(_activePanelTool!);
  }

  /// Chỉ đóng panel đang mở nếu nó KHÔNG ở chế độ chia đôi (vd Cài đặt, hoặc panel toàn màn hình).
  /// Khi đang chia đôi với chat, bấm chọn conversation vẫn giữ nguyên màn hình chia đôi.
  void _closeNonSplitPanelPages() {
    if (_isSplitPanelOpen) return;
    _closePanelPages();
  }

  String _resolveActiveGitProjectPath() {
    final session = _activeSession;
    return (_activeChatProject?.path.trim().isNotEmpty == true)
        ? _activeChatProject!.path.trim()
        : (session?.projectPath.trim().isNotEmpty == true)
        ? session!.projectPath.trim()
        : '';
  }

  ({int input, int output}) _activeProjectTokenTotals() {
    final session = _activeSession;
    final projectName = _activeChatProject?.name ?? session?.projectName ?? '';
    final projectPath = _resolveActiveGitProjectPath();
    ProjectWorkspace? matched = _activeChatProject;
    if (matched == null && (projectName.isNotEmpty || projectPath.isNotEmpty)) {
      for (final p in _projects) {
        if ((projectPath.isNotEmpty && p.path == projectPath) ||
            (projectName.isNotEmpty && p.name == projectName)) {
          matched = p;
          break;
        }
      }
    }
    var totalIn = matched?.totalInputTokens ?? 0;
    var totalOut = matched?.totalOutputTokens ?? 0;

    // Fallback cộng dồn từ danh sách sessions hiện có nếu server chưa trả tổng trên ProjectWorkspace
    if (totalIn == 0 && totalOut == 0) {
      for (final s in _sessions) {
        final sameProject =
            (projectPath.isNotEmpty && s.projectPath == projectPath) ||
            (projectName.isNotEmpty && s.projectName == projectName);
        if (!sameProject) continue;
        totalIn += s.totalInputTokens;
        totalOut += s.totalOutputTokens;
        for (final l in s.subagentLanes) {
          if (l.spawned && l.id != 'Coordinator') {
            totalIn += l.totalInputTokens;
            totalOut += l.totalOutputTokens;
          }
        }
      }
    }
    if (totalIn == 0 && totalOut == 0 && session != null) {
      totalIn = session.totalInputTokens;
      totalOut = session.totalOutputTokens;
    }
    return (input: totalIn, output: totalOut);
  }

  Future<void> _refreshActiveGitStatus({bool force = false}) async {
    final path = _resolveActiveGitProjectPath();
    if (path.isEmpty) {
      if (_activeGitStatus != null || _activeGitStatusPath.isNotEmpty) {
        setState(() {
          _activeGitStatus = null;
          _activeGitStatusPath = '';
        });
      }
      return;
    }
    final changedPath = path != _activeGitStatusPath;
    if (!force && !changedPath) {
      final last = _lastGitStatusFetchAt;
      if (last != null &&
          DateTime.now().difference(last) <
              const Duration(milliseconds: 1500)) {
        return;
      }
    }
    if (_isFetchingGitStatus && !changedPath) return;
    _isFetchingGitStatus = true;
    _lastGitStatusFetchAt = DateTime.now();
    if (changedPath && mounted) {
      setState(() {
        _activeGitStatusPath = path;
        _activeGitStatus = null;
      });
    }
    final res = await _serverFilesRepo.fetchGitStatus(
      address: _serverAddress,
      projectPath: path,
    );
    _isFetchingGitStatus = false;
    if (!mounted) return;
    if (_resolveActiveGitProjectPath() != path) return;
    if (res.ok) {
      setState(() {
        _activeGitStatusPath = path;
        _activeGitStatus = res;
      });
    }
  }

  void _syncExploreTarget() {
    final session = _activeSession;
    final projectRoot = _activeChatProject?.path ?? session?.projectPath ?? '';
    final projectName = _activeChatProject?.name ?? session?.projectName ?? '';
    _exploreTargetNotifier.value = ExploreTarget(
      projectRoot: projectRoot,
      projectName: projectName,
      fileStatuses: _explorerFileStatuses(session),
    );
    unawaited(
      _refreshActiveGitStatus(force: projectRoot != _activeGitStatusPath),
    );
  }

  /// Quay về màn hình chính: đóng mọi trang panel đang mở.
  void _closePanelPages() {
    if (_panelPages.isEmpty) return;
    setState(_completeAndClearPanels);
  }

  /// Quản lý các cột bên phải vùng nội dung ("Cửa sổ ngữ cảnh" và "Quota các CLI", loại trừ nhau nên
  /// tối đa 1 cột mở). Luôn bọc bằng Row + Expanded cố định vị trí đầu để không mất state/cuộn của chat.
  Widget _withContextPanel(Widget content) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: content),
        ContextUsageSlot(
          open: _showContextPanel,
          serverAddress: _serverAddress,
          conversationId: _contextTargetId,
          refreshKey: _contextRefreshKey,
          onClose: () => setState(() => _showContextPanel = false),
        ),
        QuotaOverviewSlot(
          open: _showQuotaPanel,
          serverAddress: _serverAddress,
          refreshKey: _quotaOverviewRefreshSeq,
          onClose: () => setState(() => _showQuotaPanel = false),
        ),
      ],
    );
  }

  /// Vùng content desktop:
  /// - Không có panel: hiện chat (hoặc split FileViewer | Chat).
  /// - Có panel và bật chia đôi: hiện split Panel | Chat bằng [ResizableSplitView].
  /// - Có panel và không chia đôi: giữ chat ở [Offstage] + [TickerMode(enabled: false)] để không
  ///   mất nháp/cuộn, đồng thời không tốn frame khi bị che, rồi mount panel toàn vùng phía trên.
  /// Nhờ [_chatHostKey] và `top.key` là [GlobalKey], việc bật/tắt checkbox chia đôi không làm mất state.
  Widget _buildDesktopContent({
    required Widget chat,
    required bool viewerOpen,
    required bool panelSplit,
  }) {
    final top = _panelPages.isEmpty ? null : _panelPages.last;
    if (top != null && !panelSplit) {
      return Stack(
        children: [
          Positioned.fill(
            child: TickerMode(
              enabled: false,
              child: Offstage(offstage: true, child: chat),
            ),
          ),
          Positioned.fill(
            child: KeyedSubtree(key: top.key, child: top.page),
          ),
        ],
      );
    }

    final Widget? leftPane = panelSplit && top != null
        ? KeyedSubtree(key: top.key, child: top.page)
        : (viewerOpen
              ? FileDiffAndContentPane(
                  key: ValueKey(_viewerFilePath),
                  serverAddress: _serverAddress,
                  filePath: _viewerFilePath!,
                  onDownloadFile: _downloadFileDirectly,
                  onClose: () => setState(() => _viewerFilePath = null),
                )
              : null);

    final activeTool = panelSplit && top != null ? _activePanelTool : null;
    final splitLayout = ref.watch(splitLayoutProvider);
    final isExplore = activeTool == SplitToolKind.explore;
    final splitKeyId = activeTool != null
        ? 'split-${activeTool.id}'
        : (viewerOpen ? 'split-viewer' : 'split-chat');

    return ResizableSplitView(
      key: ValueKey(splitKeyId),
      showLeft: leftPane != null,
      initialLeftFraction: activeTool != null
          ? splitLayout.fractionForKind(activeTool)
          : 0.5,
      defaultLeftFraction: activeTool != null
          ? SplitLayoutConfig.defaultFractionForKind(activeTool)
          : 0.5,
      minLeftWidth: activeTool != null ? (isExplore ? 480 : 300) : 280,
      minRightWidth: activeTool != null ? (isExplore ? 300 : 360) : 420,
      onFractionChanged: activeTool == null
          ? null
          : (fraction) => ref
                .read(splitLayoutProvider.notifier)
                .setToolFraction(activeTool, fraction),
      left: leftPane ?? const SizedBox.shrink(),
      right: chat,
    );
  }

  /// Khung nổi Sidebar / Rail / Explorer trên Desktop: dùng đúng chất liệu kính chung
  /// ([LiquidGlassContainer]) để đồng bộ với các khối nổi trong chat (không tint riêng).
  Widget _buildFloatingDesktopGlassPanel({
    Key? key,
    required BuildContext context,
    required Widget child,
  }) {
    return RepaintBoundary(
      child: LiquidGlassContainer(
        key: key,
        borderRadius: BorderRadius.circular(18),
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }

  /// Layout desktop: nền chat tràn full màn hình; Sidebar/Rail & Explorer nổi Liquid Glass phía trên.
  /// Vùng nội dung chat tự chừa khoảng đệm trái để không bị panel nổi che khuất.
  Widget _buildDesktopLayout(
    BuildContext context,
    ConversationSession? activeSession,
    double width,
    SplitToolsConfig splitTools,
  ) {
    final panelOpen = _panelPages.isNotEmpty;
    final panelSplit =
        panelOpen &&
        _activePanelTool != null &&
        splitTools.isEnabled(_activePanelTool!);
    final viewerOpen = !panelOpen && _viewerFilePath != null;
    final canUseChatFloatingHeader =
        !(_isLoading && activeSession == null && !_isNewConversationMode) &&
        (_isRemoteConnected || _isSocketLive || activeSession != null);
    final useFloatingHeader =
        !panelOpen && !viewerOpen && canUseChatFloatingHeader;

    const double outerMargin = 12.0;
    const double sidebarWidth = 280.0;
    final double sidebarLeftExtent =
        outerMargin +
        (_showDesktopSidebar
            ? sidebarWidth
            : DesktopConversationRail.collapsedWidth);
    final double leftOverlayWidth = sidebarLeftExtent + 6.0;

    final railConversations = [
      for (final s in _filteredSessions)
        RailConversation(
          id: s.id,
          title: s.source == kOpencodeProvider
              ? 'opencode · ${s.title}'
              : s.title,
          projectName: s.projectName,
          icon: s.source == kOpencodeProvider
              ? Icons.terminal_rounded
              : Icons.chat_bubble_outline_rounded,
          color: s.source == kOpencodeProvider
              ? context.scheme.tertiary
              : context.scheme.onSurfaceVariant,
        ),
    ];

    return Stack(
      children: [
        if (!useFloatingHeader)
          const Positioned.fill(child: ChatWallpaperSurface()),
        // Key cố định: explorer/sidebar ẩn/hiện không làm state chat bị dựng lại
        Positioned.fill(
          key: const ValueKey('desktop-main'),
          child: Padding(
            padding: EdgeInsets.only(
              left: useFloatingHeader ? 0.0 : leftOverlayWidth,
            ),
            child: _buildMainColumn(
              context,
              activeSession,
              isMobile: false,
              hideHeader: useFloatingHeader || (panelOpen && !panelSplit),
              panelSplit: panelSplit,
              activeTool: _activePanelTool,
              // Header chat chỉ dùng header nổi khi ở màn chat thuần; khi chia đôi dùng chung 1 AppBar ở trên.
              content: _withContextPanel(
                _buildDesktopContent(
                  viewerOpen: viewerOpen,
                  panelSplit: panelSplit,
                  chat: KeyedSubtree(
                    key: _chatHostKey,
                    child: _buildChatArea(
                      context,
                      activeSession,
                      desktopLeftInset: useFloatingHeader
                          ? leftOverlayWidth
                          : 0.0,
                      floatingHeader: useFloatingHeader
                          ? _buildFloatingGlassTopHeader(
                              context,
                              activeSession,
                              isMobile: false,
                            )
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // Sidebar / Rail nổi Liquid Glass bên trái
        Positioned(
          top: outerMargin,
          bottom: outerMargin,
          left: outerMargin,
          width: _showDesktopSidebar
              ? sidebarWidth
              : DesktopConversationRail.collapsedWidth,
          child: _buildFloatingDesktopGlassPanel(
            key: Key(
              _showDesktopSidebar
                  ? 'desktop-floating-sidebar'
                  : 'desktop-floating-rail',
            ),
            context: context,
            child: _showDesktopSidebar
                ? _buildAntigravitySidebar(context, isMobileDrawer: false)
                : MouseRegion(
                    onEnter: (_) => setState(() => _railHovered = true),
                    onExit: (_) => setState(() => _railHovered = false),
                    child: DesktopConversationRail(
                      conversations: railConversations,
                      selectedId: _isNewConversationMode
                          ? null
                          : _selectedSessionId,
                      onSelect: (id) {
                        final session = _sessions
                            .where((s) => s.id == id)
                            .firstOrNull;
                        if (session != null) _selectConversation(session);
                      },
                      onNewConversation: () =>
                          _startNewConversationInProject(_activeChatProject),
                      onHoverChanged: (hovered) =>
                          setState(() => _railHovered = hovered),
                      isPinned: _showDesktopSidebar,
                      onTogglePin: () => setState(
                        () => _showDesktopSidebar = !_showDesktopSidebar,
                      ),
                    ),
                  ),
          ),
        ),
        // Rail mở rộng khi hover: nổi lên trên cùng, không đẩy nội dung
        if (_railHovered && !_showDesktopSidebar)
          Positioned(
            top: outerMargin,
            bottom: outerMargin,
            left: outerMargin,
            width: sidebarWidth,
            child: MouseRegion(
              onEnter: (_) => setState(() => _railHovered = true),
              onExit: (_) => setState(() => _railHovered = false),
              child: _buildFloatingDesktopGlassPanel(
                context: context,
                child: _buildAntigravitySidebar(context, isMobileDrawer: false),
              ),
            ),
          ),
      ],
    );
  }

  /// Trạng thái thay đổi của file trong session đang chọn để tô màu explorer.
  /// Nếu một file vừa được tạo vừa được sửa thì ưu tiên "mới".
  Map<String, ExplorerChangeStatus> _explorerFileStatuses(
    ConversationSession? session,
  ) {
    final out = <String, ExplorerChangeStatus>{};
    for (final record in session?.filesTouched ?? const <FileTouchRecord>[]) {
      if (record.action == 'created') {
        out[record.path] = ExplorerChangeStatus.created;
      } else if (record.action == 'modified' &&
          out[record.path] != ExplorerChangeStatus.created) {
        out[record.path] = ExplorerChangeStatus.modified;
      }
    }
    return out;
  }

  /// Chọn một conversation từ rail hoặc sidebar
  void _selectConversation(ConversationSession session) {
    _closeNonSplitPanelPages();
    final matchedProj = _projects.firstWhere(
      (p) => p.name == session.projectName,
      orElse: () => ProjectWorkspace(
        id: session.projectName,
        name: session.projectName,
        path: session.projectPath,
        sessionCount: 1,
        runningCount: 0,
      ),
    );
    setState(() {
      _isNewConversationMode = false;
      _selectedSessionId = session.id;
      _activeChatProject = matchedProj;
      _syncDefaultSelections();
    });
    _syncExploreTarget();
    _openSelectedRoom(session);
  }

  /// Khung chính: header, banner câu hỏi, rồi nội dung (chat hoặc split viewer | chat)
  Widget _buildMainColumn(
    BuildContext context,
    ConversationSession? activeSession, {
    required bool isMobile,
    required Widget content,
    bool hideHeader = false,
    bool panelSplit = false,
    SplitToolKind? activeTool,
  }) {
    if (hideHeader) {
      return RepaintBoundary(child: content);
    }
    return RepaintBoundary(
      child: Column(
        children: [
          _buildMinimalTopHeader(
            context,
            activeSession,
            isMobile: isMobile,
            panelSplit: panelSplit,
            activeTool: activeTool,
          ),
          if (_pendingAIQuestions.isNotEmpty) _buildAIQuestionBanner(context),
          Expanded(child: content),
        ],
      ),
    );
  }

  Widget _buildHeaderMoreMenuButton(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return PopupMenuButton<String>(
      tooltip: 'Tùy chọn & Công cụ',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 42, minHeight: 42),
      icon: Icon(
        Icons.more_vert_rounded,
        size: 20,
        color: colorScheme.onSurface,
      ),
      onSelected: (value) {
        switch (value) {
          case 'new':
            _startNewConversationInProject(_activeChatProject);
            break;
          case 'agent_map':
            _openAgentMapScreen();
            break;
          case 'quota':
            _toggleQuotaOverview();
            break;
          case 'sftp':
            _openServerFileBrowser(initialTab: 0);
            break;
          case 'downloads':
            _showDownloads();
            break;
          case 'git':
            _openActiveGitHistory();
            break;
          case 'theme':
            widget.onToggleTheme();
            break;
          case 'settings':
            _openSettings();
            break;
        }
      },
      itemBuilder: (ctx) => [
        const PopupMenuItem(
          value: 'new',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.add_rounded, size: 19),
            title: Text('Cuộc hội thoại mới'),
          ),
        ),
        const PopupMenuItem(
          value: 'agent_map',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.hub_outlined, size: 19),
            title: Text('Agent map'),
          ),
        ),
        const PopupMenuItem(
          value: 'quota',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.speed_rounded, size: 19),
            title: Text('Quota các CLI'),
          ),
        ),
        const PopupMenuItem(
          value: 'sftp',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.folder_special_outlined, size: 19),
            title: Text('Duyệt SFTP Server'),
          ),
        ),
        const PopupMenuItem(
          value: 'downloads',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.download_for_offline_outlined, size: 19),
            title: Text('Tải xuống'),
          ),
        ),
        const PopupMenuItem(
          value: 'git',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.account_tree_outlined, size: 19),
            title: Text('Git Tree & History'),
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'theme',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              widget.isDarkMode
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
              size: 19,
            ),
            title: Text(widget.isDarkMode ? 'Chế độ Sáng' : 'Chế độ Tối'),
          ),
        ),
        const PopupMenuItem(
          value: 'settings',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.settings_outlined, size: 19),
            title: Text('Cài đặt'),
          ),
        ),
      ],
    );
  }

  Widget _buildHeaderQuickActionsRow(BuildContext context) {
    return SizedBox(
      height: 42,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'New Conversation',
            visualDensity: VisualDensity.compact,
            onPressed: () => _startNewConversationInProject(_activeChatProject),
            icon: const Icon(Icons.add_rounded, size: 20),
          ),
          IconButton(
            key: const Key('header-cli-quota'),
            tooltip: 'Quota các CLI (5h & tuần)',
            visualDensity: VisualDensity.compact,
            isSelected: _showQuotaPanel,
            onPressed: _toggleQuotaOverview,
            icon: Icon(
              Icons.speed_rounded,
              size: 18,
              color: _showQuotaPanel ? context.scheme.primary : null,
            ),
          ),
          IconButton(
            tooltip: 'Duyệt SFTP & Tải File từ Rust Server',
            visualDensity: VisualDensity.compact,
            onPressed: () => _openServerFileBrowser(initialTab: 0),
            icon: const Icon(Icons.folder_special_outlined, size: 18),
          ),
          IconButton(
            tooltip: 'Tải xuống',
            visualDensity: VisualDensity.compact,
            onPressed: _showDownloads,
            icon: const Icon(Icons.download_for_offline_outlined, size: 18),
          ),
          IconButton(
            tooltip: 'Xem Git Tree & Lịch sử Commit',
            visualDensity: VisualDensity.compact,
            onPressed: _openActiveGitHistory,
            icon: const Icon(Icons.account_tree_outlined, size: 18),
          ),
          IconButton(
            tooltip: 'Đổi giao diện Sáng/Tối',
            visualDensity: VisualDensity.compact,
            onPressed: widget.onToggleTheme,
            icon: Icon(
              widget.isDarkMode
                  ? Icons.light_mode_outlined
                  : Icons.dark_mode_outlined,
              size: 18,
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }

  /// Thanh Header Liquid Glass nổi kiểu Telegram iOS (trôi đè trên luồng chat)
  Widget _buildFloatingGlassTopHeader(
    BuildContext context,
    ConversationSession? activeSession, {
    required bool isMobile,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final topInset = isMobile ? MediaQuery.paddingOf(context).top : 0.0;

    final title = _isNewConversationMode
        ? 'New Conversation'
        : (activeSession?.title ?? 'Mướp Agents');
    final projectName =
        _activeChatProject?.name ??
        activeSession?.projectName ??
        'Chưa chọn project';
    final liveColor = _isSocketLive || _isRemoteConnected
        ? context.status.success
        : context.status.warning;

    final iconBtnSize = isMobile ? 38.0 : 42.0;
    Widget glassIconBtn({
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
      Color? iconColor,
    }) {
      return Tooltip(
        message: tooltip,
        child: LiquidGlassPill(
          cornerRadius: iconBtnSize / 2,
          shadowBlur: 10,
          child: InkWell(
            borderRadius: BorderRadius.circular(iconBtnSize / 2),
            onTap: onTap,
            child: SizedBox(
              width: iconBtnSize,
              height: iconBtnSize,
              child: Icon(
                icon,
                size: isMobile ? 19 : 20,
                color: iconColor ?? colorScheme.onSurface,
              ),
            ),
          ),
        ),
      );
    }

    final centerPill = LiquidGlassPill(
      cornerRadius: isMobile ? 20 : 23,
      shadowBlur: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(isMobile ? 20 : 23),
        onTap: _openSettings,
        child: SizedBox(
          width: double.infinity,
          height: isMobile ? 40 : 44,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: isMobile ? 8 : 10),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(isMobile ? 12 : 14),
                  child: Image.asset(
                    'assets/images/logo.png',
                    width: isMobile ? 24 : 28,
                    height: isMobile ? 24 : 28,
                    fit: BoxFit.cover,
                  ),
                ),
                SizedBox(width: isMobile ? 7 : 9),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleSmall?.copyWith(
                          fontSize: isMobile ? 13.5 : 14,
                          fontWeight: FontWeight.w700,
                          color: colorScheme.onSurface,
                          height: 1.15,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: liveColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              isMobile
                                  ? '$projectName • ${_isSocketLive ? "Live" : "Offline"}'
                                  : '$projectName • ${_isSocketLive ? "Socket.IO • $_serverAddress" : _serverAddress}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: colorScheme.onSurfaceVariant,
                                height: 1.15,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    Widget buildRightPill({required bool compact}) {
      return LiquidGlassPill(
        cornerRadius: 21,
        shadowBlur: 10,
        child: compact
            ? _buildHeaderMoreMenuButton(context)
            : _buildHeaderQuickActionsRow(context),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 8 : 16,
        topInset + (isMobile ? 4 : 10),
        isMobile ? 8 : 16,
        0,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final compactHeader = isMobile || constraints.maxWidth < 520;
              return Row(
                children: [
                  glassIconBtn(
                    icon: isMobile
                        ? Icons.menu_rounded
                        : Icons.view_sidebar_outlined,
                    tooltip: isMobile
                        ? 'Mở danh sách Project'
                        : 'Ẩn/Hiện Sidebar',
                    onTap: () {
                      if (isMobile) {
                        _scaffoldKey.currentState?.openDrawer();
                      } else {
                        setState(
                          () => _showDesktopSidebar = !_showDesktopSidebar,
                        );
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: centerPill),
                  const SizedBox(width: 8),
                  buildRightPill(compact: compactHeader),
                ],
              );
            },
          ),
          if (_pendingAIQuestions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _buildAIQuestionBanner(context),
            ),
        ],
      ),
    );
  }

  /// Nội dung chat: trạng thái tải / mất kết nối, hoặc ChatCanvasView
  Widget _buildChatArea(
    BuildContext context,
    ConversationSession? activeSession, {
    Widget? floatingHeader,
    double desktopLeftInset = 0.0,
  }) {
    if (_isLoading && activeSession == null && !_isNewConversationMode) {
      return Padding(
        padding: EdgeInsets.only(left: desktopLeftInset),
        child: const Center(child: ThrottledSpinner(size: 36, strokeWidth: 4)),
      );
    }
    if (!_isRemoteConnected && !_isSocketLive && activeSession == null) {
      return Padding(
        padding: EdgeInsets.only(left: desktopLeftInset),
        child: _buildDisconnectedView(context),
      );
    }
    final outgoingBanner = _outgoingStatusBannerInfo();
    final syncState = _syncController.state;
    final isDetailLoading =
        !_isNewConversationMode &&
        syncState.phase == ConversationSyncPhase.loading &&
        syncState.steps.isEmpty;
    final detailFailed =
        !_isNewConversationMode &&
        syncState.phase == ConversationSyncPhase.error &&
        syncState.steps.isEmpty;
    final openCid = _selectedSessionId;
    if (!_isNewConversationMode &&
        openCid != null &&
        openCid.isNotEmpty &&
        _sourceSupportsAccount(_sourceOfConversation(openCid))) {
      // Cần biết hội thoại thuộc tài khoản sandbox nào để menu model đánh dấu đúng CLI; đọc một lần
      unawaited(_loadConvAccount(openCid, _sourceOfConversation(openCid)));
    }
    return ChatCanvasView(
      outgoingMessages: _outgoingState.visibleFor(_outgoingKeyForView),
      onRetryOutgoing: _retryOutgoing,
      onCancelOutgoing: _cancelOutgoing,
      outgoingStatusLabel: outgoingBanner.label,
      isCheckingOutgoingStatus: outgoingBanner.checking,
      onRecheckOutgoingStatus: outgoingBanner.onRecheck,
      draftId: _isNewConversationMode ? _currentDraftId : null,
      syncBlockedReason: _computeSyncBlockedReason(),
      onRetrySync: _resolveRetrySyncCallback(),
      floatingTopHeader: floatingHeader,
      desktopLeftInset: desktopLeftInset,
      workspaceRoot: _serverWorkspaceRoot,
      session: activeSession,
      projects: _projects,
      selectedProject: _activeChatProject,
      availableAgents: _availableAgents,
      availableModels: _availableModels,
      modelLabels: _modelLabels,
      effortLevels: _effortLevels,
      modelContextLimits: _modelContextLimits,
      quotaScope: _quotaScope,
      quotaModel: _quotaTarget.model,
      quotaReports: Map.of(_quotaReports),
      selectedAgent: _selectedAgent,
      selectedModel: _selectedModel,
      isNewConversationMode: _isNewConversationMode,
      isSending: _isSendingPrompt,
      activeStream: _currentSessionStream,
      lastDownloadedFilePath: _lastDownloadedFile?.path,
      lastDownloadedFileName: _lastDownloadedFile?.name,
      pendingClaudeInteraction: _pendingClaudeInteraction,
      onRespondClaudeInteraction: _respondClaudeInteraction,
      onSelectProject: (p) {
        // Đang mở conversation: đổi project = chuyển sang conversation mới trong project đó,
        // để project hiển thị luôn khớp với nơi prompt được gửi.
        if (_openConversationExact != null) {
          _startNewConversationInProject(p);
          return;
        }
        setState(() => _activeChatProject = p);
        _syncExploreTarget();
      },
      onSelectAgent: (a) {
        setState(() => _selectedAgent = a);
      },
      onSelectModel: (m) {
        setState(() {
          _selectedModel = m;
          _modelBySession[_modelMemoryKey] = m;
        });
      },
      onStartNewConversation: () =>
          _startNewConversationInProject(_activeChatProject),
      onSendMessage: _handleSendPrompt,
      agyAccountId: _openAccountId,
      newChatPmMode: _pendingPmMode,
      onNewChatPmModeChanged: (on) => setState(() {
        _newChatPmMode = on;
        _newChatPmDraftId = _currentDraftId;
      }),
      // Luôn truyền: chat có sẵn đổi tài khoản (agy, Claude Code, Codex) thì lượt kế đi qua bàn giao liên tục
      agySandboxModels: _agySandboxModels,
      claudeSandboxModels: _claudeSandboxModels,
      codexSandboxModels: _codexSandboxModels,
      onAgyAccountChanged: (id) {
        if (!_isNewConversationMode) {
          final cid = _selectedSessionId;
          if (cid == null || cid.isEmpty) return;
          setState(() => _chosenAccount[cid] = id ?? '');
          return;
        }
        setState(() {
          _newChatAccountId = id;
          _newChatAccountDraftId = _currentDraftId;
        });
      },
      serverBaseUrl: normalizeBaseUrl(_serverAddress),
      onStopTurn: _handleStopTurn,
      onAnswerPermission: _handleAnswerPermission,
      onAnswerPlan: _handleAnswerPlan,
      onRecheckAgyVerification: _recheckAgyVerification,
      pendingRetry: _pendingRetryFor(_selectedSessionId),
      onCancelRetry: _selectedSessionId == null
          ? null
          : () => _cancelRetry(_selectedSessionId!),
      onSendRetryNow: _selectedSessionId == null
          ? null
          : () => _sendRetryNow(_selectedSessionId!),
      pendingSchedules: _pendingSchedules,
      cancellingScheduleIds: _cancellingScheduleIds,
      cancellingRetryConversationIds: _cancellingRetryConversations,
      decisionBusyConversationIds: _decisionBusyConversations,
      isDetailLoading: isDetailLoading,
      detailFailed: detailFailed,
      schedulingInFlight: _schedulingConversationIds.contains(
        _selectedSessionId,
      ),
      pendingRetryDecisions: _pendingRetryDecisions,
      onConfirmRetryDecision: _confirmRetryDecision,
      onDismissRetryDecision: _dismissRetryDecision,
      onScheduleSend: _scheduleSend,
      onCancelSchedule: _cancelSchedule,
      onFetchRetryConfig: (cid) => _interactionsRepo.fetchRetryConfig(
        address: _serverAddress,
        conversationId: cid,
      ),
      onSaveRetryConfig: (cfg) => _interactionsRepo.saveRetryConfig(
        address: _serverAddress,
        config: cfg,
      ),
      onOpenFileBrowser: () => _openServerFileBrowser(initialTab: 0),
      onOpenChangesTab: () => _openServerFileBrowser(initialTab: 1),
      onInspectFileChange: _inspectFileChange,
      onDownloadFile: _downloadFileDirectly,
      onOpenDownloadedFile: (path) =>
          DownloadedFileAction.forName(_lastDownloadedFile?.name ?? path)
              .launch(context, _serverFilesRepo, path),
      onApprovePlan: _handleApprovePlan,
      onRejectPlan: _handleRejectPlan,
      onCancelPlan: _handleCancelPlan,
      onLoadOlderHistory: _handleLoadOlderHistory,
      onFetchClaudeExtensions: _handleFetchClaudeExtensions,
      onFetchMcpTools: _handleFetchMcpTools,
      onOpenTurnAgentMap: _openTurnAgentMap,
      onOpenContextUsage: _toggleContextUsage,
      onOpenCreateProject: () => _showCreateProjectDialog(context),
      onGitPush: _handleGitPush,
      onOpenGitHistory: _openActiveGitHistory,
      onShareFromStep: _shareFromStep,
      gitStatus: _activeGitStatusPath == _resolveActiveGitProjectPath()
          ? _activeGitStatus
          : null,
      projectTotalInputTokens: _activeProjectTokenTotals().input,
      projectTotalOutputTokens: _activeProjectTokenTotals().output,
    );
  }

  /// Thanh Header dùng chung ở trên cùng (dùng khi chia đôi màn hình, xem file, hoặc mất kết nối).
  /// Khi [panelSplit] = true, màn hình chia đôi và chat dùng chung đúng 1 AppBar này.
  Widget _buildMinimalTopHeader(
    BuildContext context,
    ConversationSession? activeSession, {
    required bool isMobile,
    bool panelSplit = false,
    SplitToolKind? activeTool,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final title = _isNewConversationMode
        ? 'New Conversation'
        : (activeSession?.title ?? 'Mướp Agents');
    final projectName =
        _activeChatProject?.name ??
        activeSession?.projectName ??
        'Chưa chọn project';
    final live = _isSocketLive || _isRemoteConnected;

    Widget circlePillBtn({
      required IconData icon,
      required String tooltip,
      required VoidCallback onPressed,
    }) {
      return Tooltip(
        message: tooltip,
        child: GlassHeaderSurface(
          borderRadius: 21,
          child: InkWell(
            borderRadius: BorderRadius.circular(21),
            onTap: onPressed,
            child: SizedBox(
              width: 42,
              height: 42,
              child: Icon(icon, size: 20, color: colorScheme.onSurface),
            ),
          ),
        ),
      );
    }

    final chatTitlePill = GlassHeaderSurface(
      borderRadius: 22,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: _openSettings,
        child: SizedBox(
          width: double.infinity,
          height: 44,
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(13),
                child: Image.asset(
                  'assets/images/logo.png',
                  width: 26,
                  height: 26,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleSmall?.copyWith(
                        fontSize: isMobile ? 13 : 14,
                        fontWeight: FontWeight.w700,
                        color: colorScheme.onSurface,
                        height: 1.15,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: live
                                ? context.status.success
                                : context.status.warning,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            projectName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: 10.5,
                              color: colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 10 : 16,
        isMobile ? 6 : 10,
        isMobile ? 10 : 16,
        6,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compactActions =
              isMobile ||
              (panelSplit
                  ? constraints.maxWidth < 940
                  : constraints.maxWidth < 520);
          final compactSplitLabel = constraints.maxWidth < 720;

          return Row(
            children: [
              circlePillBtn(
                tooltip: isMobile ? 'Mở danh sách Project' : 'Ẩn/Hiện Sidebar',
                icon: isMobile
                    ? Icons.menu_rounded
                    : Icons.view_sidebar_outlined,
                onPressed: () {
                  if (isMobile) {
                    _scaffoldKey.currentState?.openDrawer();
                  } else {
                    setState(() => _showDesktopSidebar = !_showDesktopSidebar);
                  }
                },
              ),
              if (panelSplit) ...[
                const SizedBox(width: 8),
                circlePillBtn(
                  tooltip: _panelPages.length > 1 ? 'Quay lại' : 'Đóng',
                  icon: Icons.arrow_back_rounded,
                  onPressed: _closeTopPanel,
                ),
                const SizedBox(width: 8),
                Flexible(
                  flex: 2,
                  child: ValueListenableBuilder<PanelHeaderData?>(
                    valueListenable: _panelHeaderNotifier,
                    builder: (context, header, _) {
                      final titleWidget =
                          header?.titleWidget ??
                          Text(
                            header?.title ?? activeTool?.label ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: colorScheme.onSurface,
                            ),
                          );
                      final actions = header?.actions ?? const <Widget>[];
                      return GlassHeaderSurface(
                        key: const Key('shared-split-tool-header'),
                        borderRadius: 22,
                        padding: const EdgeInsets.only(left: 12, right: 4),
                        child: SizedBox(
                          height: 44,
                          child: Row(
                            children: [
                              if (activeTool != null) ...[
                                Icon(
                                  activeTool.icon,
                                  size: 16,
                                  color: colorScheme.primary,
                                ),
                                const SizedBox(width: 8),
                              ],
                              Expanded(
                                child: DefaultTextStyle.merge(
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: colorScheme.onSurface,
                                  ),
                                  child: titleWidget,
                                ),
                              ),
                              if (actions.isNotEmpty) ...actions,
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(width: 8),
              Expanded(flex: 3, child: chatTitlePill),
              if (panelSplit && activeTool != null) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: 'Chia đôi màn hình với chat',
                  child: GlassHeaderSurface(
                    key: const Key('panel-split-pill'),
                    borderRadius: 21,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(21),
                      onTap: () => ref
                          .read(splitToolsProvider.notifier)
                          .setToolEnabled(activeTool, false),
                      child: SizedBox(
                        height: 42,
                        child: Padding(
                          padding: EdgeInsets.only(
                            left: 4,
                            right: compactSplitLabel ? 4 : 12,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Checkbox(
                                key: const Key('panel-split-checkbox'),
                                value: true,
                                onChanged: (v) {
                                  if (v != null) {
                                    ref
                                        .read(splitToolsProvider.notifier)
                                        .setToolEnabled(activeTool, v);
                                  }
                                },
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                              if (!compactSplitLabel)
                                Text(
                                  'Chia đôi',
                                  style: textTheme.labelMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: colorScheme.onSurface,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 8),
              GlassHeaderSurface(
                borderRadius: 21,
                child: compactActions
                    ? _buildHeaderMoreMenuButton(context)
                    : _buildHeaderQuickActionsRow(context),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Bottom sheet đổi theme widget User, widget AI phản hồi và 6 kiểu hình nền

  /// Sidebar trái chuẩn Antigravity: phân nhóm theo Project Workspace
  Widget _buildAntigravitySidebar(
    BuildContext context, {
    required bool isMobileDrawer,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final filtered = _filteredSessions;

    final groupedByProject = <String, List<ConversationSession>>{};
    for (final s in filtered) {
      groupedByProject.putIfAbsent(s.projectName, () => []).add(s);
    }

    if (_searchQuery.isEmpty) {
      for (final p in _projects) {
        groupedByProject.putIfAbsent(p.name, () => []);
      }
    }

    // Conversation đã ghim lên đầu trong từng project
    for (final key in groupedByProject.keys.toList()) {
      groupedByProject[key] = pinnedFirst(groupedByProject[key]!);
    }

    // Project đã ghim lên đầu danh sách WORKSPACES
    final pinnedProjects = {
      for (final p in _projects)
        if (p.pinned) p.name,
    };
    final projectNames = pinnedProjectNamesFirst(
      groupedByProject.keys.toList(),
      pinnedProjects,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Header Sidebar: Mướp Agents + New Chat
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: Image.asset(
                  'assets/images/logo.png',
                  width: 22,
                  height: 22,
                  fit: BoxFit.contain,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Mướp Agents',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Tạo Project Mới',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                onPressed: () {
                  _showCreateProjectDialog(context);
                },
              ),
              IconButton(
                tooltip: 'New Conversation',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.edit_square, size: 17),
                onPressed: () {
                  _startNewConversationInProject(_activeChatProject);
                  if (isMobileDrawer && Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  }
                },
              ),
            ],
          ),
        ),

        // Menu SSH, Docker, Tiến trình, Màn hình + tuỳ biến checkbox chia đôi màn hình với chat
        _buildSidebarToolsSection(context, isMobileDrawer: isMobileDrawer),

        // 2. Ô tìm kiếm gọn
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: TextField(
            controller: _searchController,
            onChanged: (v) => setState(() => _searchQuery = v.trim()),
            style: textTheme.bodySmall,
            decoration: InputDecoration(
              hintText: 'Search conversations...',
              prefixIcon: const Icon(Icons.search_rounded, size: 16),
              isDense: true,
              filled: true,
              fillColor: colorScheme.onSurface.withValues(
                alpha: Theme.of(context).brightness == Brightness.dark
                    ? 0.08
                    : 0.06,
              ),
              contentPadding: const EdgeInsets.symmetric(vertical: 8),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),

        // Tiêu đề phân mục Workspaces, Nút Clean & Nút Tạo Project nhanh
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 10, 4),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            runSpacing: 2,
            children: [
              Text(
                'WORKSPACES',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontSize: 10,
                  letterSpacing: 0.8,
                  color: colorScheme.onSurfaceVariant.withAlpha(160),
                ),
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 2,
                runSpacing: 2,
                children: [
                  AnimatedSwitcher(
                    duration: reduceMotionOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 160),
                    child: _cleaningOldConversations
                        ? Padding(
                            key: ValueKey('clean-busy-$_cleaningStatusLabel'),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ThrottledSpinner(
                                  size: 11,
                                  strokeWidth: 1.6,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _cleaningStatusLabel,
                                  style: textTheme.labelSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 10.5,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : PopupMenuButton<String>(
                            key: const Key('sidebar-workspaces-menu'),
                            tooltip: 'Tùy chọn Workspaces',
                            padding: EdgeInsets.zero,
                            iconSize: 15,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 24,
                            ),
                            icon: Icon(
                              Icons.more_horiz_rounded,
                              size: 15,
                              color: colorScheme.onSurfaceVariant,
                            ),
                            onSelected: (value) {
                              switch (value) {
                                case 'collapse-all':
                                  _collapseAllWorkspaces();
                                case 'clean':
                                  unawaited(_cleanOldConversations());
                              }
                            },
                            itemBuilder: (context) => [
                              PopupMenuItem<String>(
                                key: const Key('sidebar-collapse-all'),
                                value: 'collapse-all',
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.unfold_less_rounded,
                                      size: 17,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 8),
                                    const Text('Thu gọn tất cả project'),
                                  ],
                                ),
                              ),
                              PopupMenuItem<String>(
                                key: const Key('sidebar-clean-conversations'),
                                value: 'clean',
                                child: Tooltip(
                                  message: 'Dọn conversation quá 1 tháng không tương tác, không ghim vào Thùng rác',
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.cleaning_services_outlined,
                                        size: 17,
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 8),
                                      const Text('Clean'),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
                  InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: () => _showCreateProjectDialog(context),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.add_rounded,
                            size: 13,
                            color: colorScheme.primary,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            'Tạo Project',
                            style: textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              fontSize: 10.5,
                              color: colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        // 3. Danh sách Workspaces / Projects và các cuộc hội thoại
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            itemCount: projectNames.length,
            findChildIndexCallback: (key) {
              if (key is! ValueKey<String>) return null;
              final i = projectNames.indexWhere(
                (n) => key.value == 'ws-folder-$n',
              );
              return i < 0 ? null : i;
            },
            itemBuilder: (context, index) {
              final projName = projectNames[index];
              final projSessions = groupedByProject[projName] ?? const [];
              final projWorkspace = _projects.firstWhere(
                (p) => p.name == projName,
                orElse: () => ProjectWorkspace(
                  id: projName,
                  name: projName,
                  // Đường dẫn thật của conversation trong nhóm (không đoán đường dẫn từ tên nhóm)
                  path:
                      projSessions.isNotEmpty &&
                          projSessions.first.projectPath.isNotEmpty
                      ? projSessions.first.projectPath
                      : joinServerPath(_serverWorkspaceRoot, projName),
                  sessionCount: projSessions.length,
                  runningCount: 0,
                ),
              );

              return _buildWorkspaceFolder(
                context,
                projWorkspace,
                projSessions,
                closeDrawerOnTap: isMobileDrawer,
              );
            },
          ),
        ),

        // 4. Footer trạng thái Rust Server & Tải File
        UpdateBanner(
          serverAddress: _serverAddress,
          onTap: () {
            if (isMobileDrawer) Navigator.of(context).pop();
            unawaited(_openSettings());
          },
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: colorScheme.outlineVariant)),
          ),
          child: Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _openSettings,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Icon(
                          Icons.dns_outlined,
                          size: 15,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _remoteHostName.isNotEmpty
                                ? '$_remoteHostName ($_serverAddress)'
                                : 'Rust Server: $_serverAddress',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Tải File từ Server',
                visualDensity: VisualDensity.compact,
                onPressed: _openServerFileBrowser,
                icon: Icon(
                  Icons.cloud_download_outlined,
                  size: 17,
                  color: colorScheme.primary,
                ),
              ),
              IconButton(
                tooltip: 'Cài đặt',
                visualDensity: VisualDensity.compact,
                onPressed: _openSettings,
                icon: Icon(
                  Icons.settings_outlined,
                  size: 16,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSidebarToolsSection(
    BuildContext context, {
    required bool isMobileDrawer,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final splitTools = ref.watch(splitToolsProvider);
    final activeTool = _panelPages.isEmpty ? null : _activePanelTool;
    final reduceMotion = reduceMotionOf(context);

    Widget buildToolPage(SplitToolKind kind) {
      _syncExploreTarget();
      return switch (kind) {
        SplitToolKind.ssh => const SshHostsScreen(),
        SplitToolKind.docker => const DockerHostsScreen(),
        SplitToolKind.processes => const ProcessHostsScreen(),
        SplitToolKind.screen => const ScreenStreamScreen(),
        SplitToolKind.explore => ExplorePanelScreen(
          targetListenable: _exploreTargetNotifier,
          onDownloadFile: _downloadFileDirectly,
        ),
      };
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: 4,
            children: [
              for (final kind in SplitToolKind.values)
                TextButton.icon(
                  key: Key('sidebar-tool-${kind.id}'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    backgroundColor: activeTool == kind
                        ? colorScheme.primaryContainer.withAlpha(140)
                        : null,
                  ),
                  onPressed: () {
                    if (Navigator.of(context).canPop() && isMobileDrawer) {
                      Navigator.of(context).pop();
                    }
                    _openFromSidebar(context, buildToolPage(kind), tool: kind);
                  },
                  icon: Icon(kind.icon, size: 16, color: colorScheme.primary),
                  label: Text(
                    kind.label,
                    style: textTheme.labelMedium?.copyWith(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              TextButton.icon(
                key: const Key('sidebar-trash'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                onPressed: () {
                  if (Navigator.of(context).canPop() && isMobileDrawer) {
                    Navigator.of(context).pop();
                  }
                  _openFromSidebar(context, const TrashScreen());
                },
                icon: Icon(
                  Icons.delete_sweep_rounded,
                  size: 16,
                  color: colorScheme.primary,
                ),
                label: Text(
                  'Thùng rác',
                  style: textTheme.labelMedium?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                key: const Key('sidebar-api-docs'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                onPressed: () {
                  if (Navigator.of(context).canPop() && isMobileDrawer) {
                    Navigator.of(context).pop();
                  }
                  _openFromSidebar(context, const ApiDocsScreen());
                },
                icon: Icon(
                  Icons.api_rounded,
                  size: 16,
                  color: colorScheme.primary,
                ),
                label: Text(
                  'API',
                  style: textTheme.labelMedium?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (!isMobileDrawer) ...[
            const SizedBox(height: 2),
            InkWell(
              key: const Key('split-customizer-toggle'),
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(
                () => _isSplitCustomizerExpanded = !_isSplitCustomizerExpanded,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.vertical_split_rounded,
                      size: 14,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Chia đôi với chat',
                        style: textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest.withAlpha(
                          110,
                        ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${splitTools.enabledCount}/${SplitToolKind.values.length}',
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: colorScheme.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(
                      _isSplitCustomizerExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 16,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            AnimatedSize(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: _isSplitCustomizerExpanded
                  ? Container(
                      key: const Key('split-customizer-list'),
                      margin: const EdgeInsets.only(top: 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest.withAlpha(
                          65,
                        ),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: colorScheme.outlineVariant.withAlpha(70),
                          width: 0.8,
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final kind in SplitToolKind.values)
                            InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: () => ref
                                  .read(splitToolsProvider.notifier)
                                  .toggleTool(kind),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 2,
                                ),
                                child: Row(
                                  children: [
                                    Checkbox(
                                      key: Key(
                                        'split-tool-checkbox-${kind.id}',
                                      ),
                                      value: splitTools.isEnabled(kind),
                                      onChanged: (v) {
                                        if (v != null) {
                                          ref
                                              .read(splitToolsProvider.notifier)
                                              .setToolEnabled(kind, v);
                                        }
                                      },
                                      visualDensity: VisualDensity.compact,
                                      materialTapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(
                                      kind.icon,
                                      size: 14,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        kind.label,
                                        style: textTheme.labelMedium?.copyWith(
                                          color: colorScheme.onSurface,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildWorkspaceFolder(
    BuildContext context,
    ProjectWorkspace project,
    List<ConversationSession> projectSessions, {
    required bool closeDrawerOnTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final hasSelected =
        projectSessions.any((s) => s.id == _selectedSessionId) ||
        (_activeChatProject?.name == project.name);

    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        key: ValueKey('ws-folder-${project.name}'),
        controller: _folderControllers.putIfAbsent(
          project.name,
          ExpansibleController.new,
        ),
        initiallyExpanded:
            _folderOpen[project.name] ??
            (projectSessions.isNotEmpty || hasSelected),
        onExpansionChanged: (open) => _folderOpen[project.name] = open,
        tilePadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
        childrenPadding: const EdgeInsets.only(left: 10, right: 4, bottom: 4),
        visualDensity: VisualDensity.compact,
        leading: Icon(
          Icons.folder_outlined,
          size: 16,
          color: hasSelected
              ? colorScheme.primary
              : colorScheme.onSurfaceVariant,
        ),
        title: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  if (project.pinned) ...[
                    Tooltip(
                      message: 'Đã ghim',
                      child: Icon(
                        Icons.push_pin_rounded,
                        size: 11,
                        color: hasSelected
                            ? colorScheme.primary
                            : colorScheme.primary.withAlpha(180),
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Tooltip(
                      message: project.name,
                      child: Text(
                        project.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelMedium?.copyWith(
                          fontWeight: hasSelected
                              ? FontWeight.w800
                              : FontWeight.w600,
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  if (projectSessions.isNotEmpty) ...[
                    Container(
                      margin: const EdgeInsets.only(left: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5.5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: hasSelected
                            ? colorScheme.primary.withAlpha(30)
                            : colorScheme.surfaceContainerHighest.withAlpha(
                                120,
                              ),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${projectSessions.length}',
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: hasSelected
                              ? colorScheme.primary
                              : colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (project.gitSyncStatus?.isAhead == true &&
                project.gitSyncStatus!.aheadCount > 0) ...[
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 4),
                padding: const EdgeInsets.symmetric(
                  horizontal: 5,
                  vertical: 1.5,
                ),
                decoration: BoxDecoration(
                  color: context.status.warning.withAlpha(35),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(
                    color: context.status.warning.withAlpha(120),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.cloud_upload_outlined,
                      size: 10,
                      color: context.status.warning,
                    ),
                    const SizedBox(width: 2),
                    Text(
                      '${project.gitSyncStatus!.aheadCount}',
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.bold,
                        color: context.status.warning,
                      ),
                    ),
                  ],
                ),
              ),
            ],
            _buildProjectMenu(
              context,
              project,
              closeDrawerOnTap: closeDrawerOnTap,
            ),
          ],
        ),
        children: [
          if (projectSessions.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
              child: Align(
                alignment: Alignment.centerLeft,
                // Chưa tải xong danh sách thì hiện đang tải, không hiện "trống" giả
                child: _isLoading
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const ThrottledSpinner(size: 10, strokeWidth: 1.6),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              'Đang tải conversation…',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                color: colorScheme.onSurfaceVariant.withAlpha(
                                  150,
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    : Text(
                        'Chưa có conversation',
                        style: textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant.withAlpha(150),
                        ),
                      ),
              ),
            )
          else ...[
            () {
              const int pageSize = 5;
              final int totalSessions = projectSessions.length;
              final bool searching = _searchQuery.isNotEmpty;
              final int wantedCount =
                  _visibleSessionCounts[project.name] ?? pageSize;
              final int visibleCount = searching || wantedCount > totalSessions
                  ? totalSessions
                  : wantedCount;
              final visibleSessions = projectSessions
                  .take(visibleCount)
                  .toList();
              final int remainingCount = totalSessions - visibleCount;
              final bool canShowMore = remainingCount > 0;
              final bool canCollapse = visibleCount > pageSize;

              Widget pill({
                required Key key,
                required IconData icon,
                required String label,
                required VoidCallback onTap,
              }) {
                return InkWell(
                  key: key,
                  borderRadius: BorderRadius.circular(6),
                  onTap: onTap,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainerHighest.withAlpha(90),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: colorScheme.outlineVariant.withAlpha(60),
                        width: 0.8,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 14, color: colorScheme.primary),
                        if (label.isNotEmpty) ...[
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: colorScheme.primary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              }

              return AnimatedSize(
                duration: reduceMotionOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                alignment: Alignment.topCenter,
                curve: Curves.easeOutCubic,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final session in visibleSessions)
                      _buildSidebarConversationItem(
                        context,
                        session,
                        !_isNewConversationMode &&
                            session.id == _selectedSessionId,
                        closeDrawerOnTap: closeDrawerOnTap,
                      ),
                    if (!searching && (canShowMore || canCollapse))
                      Padding(
                        padding: const EdgeInsets.only(
                          top: 2,
                          bottom: 4,
                          left: 4,
                          right: 4,
                        ),
                        child: Row(
                          children: [
                            if (canShowMore)
                              Expanded(
                                child: pill(
                                  key: Key('sidebar-show-more-${project.name}'),
                                  icon: Icons.keyboard_arrow_down_rounded,
                                  label: remainingCount > pageSize
                                      ? 'Xem thêm $pageSize ($remainingCount còn lại)'
                                      : 'Xem thêm ($remainingCount còn lại)',
                                  onTap: () => setState(() {
                                    _visibleSessionCounts[project.name] =
                                        visibleCount + pageSize;
                                  }),
                                ),
                              ),
                            if (canShowMore && canCollapse)
                              const SizedBox(width: 6),
                            if (canCollapse)
                              Tooltip(
                                message: 'Thu gọn danh sách',
                                child: pill(
                                  key: Key(
                                    'sidebar-collapse-list-${project.name}',
                                  ),
                                  icon: Icons.keyboard_arrow_up_rounded,
                                  label: canShowMore ? '' : 'Thu gọn danh sách',
                                  onTap: () => setState(() {
                                    _visibleSessionCounts.remove(project.name);
                                  }),
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              );
            }(),
          ],
        ],
      ),
    );
  }

  Widget _buildSidebarConversationItem(
    BuildContext context,
    ConversationSession session,
    bool isSelected, {
    required bool closeDrawerOnTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isRunning = _isSessionRunningNow(session);

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () {
          _selectConversation(session);
          if (closeDrawerOnTap && Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: isSelected
                ? colorScheme.primaryContainer.withAlpha(140)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              if (isRunning) ...[
                // Chỉ báo "đang chạy" trong sidebar: quay 12 khung/giây (thay vì vsync 60) để không
                // buộc Flutter dựng frame và blur lại kính phía trên liên tục.
                const ThrottledSpinner(size: 10, strokeWidth: 1.8, fps: 12),
                const SizedBox(width: 8),
              ] else if (session.isInterrupted) ...[
                Icon(
                  Icons.pause_circle_outline_rounded,
                  size: 13,
                  color: context.status.warning,
                ),
                const SizedBox(width: 8),
              ] else ...[
                Icon(
                  Icons.chat_bubble_outline_rounded,
                  size: 13,
                  color: isSelected
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
              ],
              if (session.pinned) ...[
                Tooltip(
                  message: 'Đã ghim',
                  child: Icon(
                    Icons.push_pin_rounded,
                    size: 11,
                    color: isSelected
                        ? colorScheme.primary
                        : colorScheme.primary.withAlpha(170),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Expanded(
                child: Text(
                  session.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                    color: isSelected
                        ? colorScheme.onSurface
                        : colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (session.source == kOpencodeProvider) ...[
                const SizedBox(width: 4),
                Tooltip(
                  message: 'opencode',
                  child: OpencodeBrandIcon(
                    size: 11,
                    color: colorScheme.tertiary,
                  ),
                ),
              ],
              _buildConversationMenu(session),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDisconnectedView(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.cloud_off_rounded,
                size: 40,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 12),
              Text(
                'Chưa kết nối tới Rust Server ($_serverAddress)',
                textAlign: TextAlign.center,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _openSettings,
                    icon: const Icon(Icons.settings_ethernet_rounded, size: 16),
                    label: const Text('Cài đặt máy chủ'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      _connectionRepo.connectSocket(_serverAddress);
                      _refreshSessions(silent: false);
                    },
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Thử lại'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Một trang đẩy lên vùng chính. [done] hoàn thành khi trang đóng.
class _PanelEntry {
  _PanelEntry(this.key, this.page);

  final GlobalKey key;
  final Widget page;
  final Completer<void> done = Completer<void>();
}
