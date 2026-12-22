import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/theme/chat_theme_painter.dart';
import 'package:muop_agent/features/dashboard/presentation/widgets/chat_theme_picker_sheet.dart';
import 'package:muop_agent/features/api_docs/presentation/api_docs_screen.dart';
import 'package:muop_agent/features/trash/presentation/trash_screen.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/resizable_split.dart';
import 'package:muop_agent/features/agy_auth/data/agy_verification_api.dart';
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/bridge/domain/bridge_repository.dart';
import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_repository.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_global_banner.dart';
import 'package:muop_agent/features/settings/presentation/settings_screen.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/domain/pending_new_conversation.dart';
import 'package:muop_agent/features/sessions/domain/selection_detail.dart';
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
import 'package:muop_agent/features/projects/presentation/explore_panel_screen.dart';
import 'package:muop_agent/features/projects/presentation/project_git_history_sheet.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/sftp/presentation/download_progress.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';
import 'package:muop_agent/features/sessions/presentation/share_history_sheet.dart';
import 'package:muop_agent/features/sessions/presentation/desktop_conversation_rail.dart';
import 'package:muop_agent/features/setup/presentation/setup_flow.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_hosts_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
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
  });

  final String serverAddress;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final Color seedColor;
  final ValueChanged<Color> onSeedColorChanged;

  @override
  ConsumerState<DashboardScreenView> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreenView> {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  /// Trang SSH / Docker / log đang mở trong vùng chính (desktop), xếp chồng lên màn hình chính
  final List<_PanelEntry> _panelPages = [];
  SplitToolKind? _activePanelTool;
  bool _isSplitCustomizerExpanded = false;
  final GlobalKey _chatHostKey = GlobalKey();
  final PanelHeaderNotifier _panelHeaderNotifier = PanelHeaderNotifier();
  final ValueNotifier<ExploreTarget> _exploreTargetNotifier =
      ValueNotifier<ExploreTarget>(const ExploreTarget(projectRoot: ''));
  final ChatRepository _chatRepo = AppDependencies.chat;
  final ConnectionRepository _connectionRepo = AppDependencies.connection;
  final InteractionsRepository _interactionsRepo = AppDependencies.interactions;
  final ProjectsRepository _projectsRepo = AppDependencies.projects;
  final ServerFilesRepository _serverFilesRepo = AppDependencies.serverFiles;
  final SessionRepository _sessionsRepo = AppDependencies.sessions;
  final TextEditingController _searchController = TextEditingController();

  String get _serverAddress => widget.serverAddress;
  bool _isRemoteConnected = false;
  bool _isSocketLive = false;
  String _remoteHostName = '';
  // Thư mục gốc lấy từ server (meta), không đoán đường dẫn trên client
  String _serverWorkspaceRoot = '';
  String _serverHomeDir = '';

  List<ConversationSession> _sessions = [];
  List<ProjectWorkspace> _projects = [];
  List<String> _availableModels = defaultModels;
  Map<String, String> _modelLabels = {};
  // Model và nhãn của máy đang kết nối; `_availableModels` / `_modelLabels` là hợp của cả hai nguồn
  List<String> _localModels = defaultModels;
  Map<String, String> _localLabels = {};

  // Máy phụ qua cầu nối (xem features/bridge). Model máy phụ có tiền tố `peer:`.
  final BridgeRepository _bridgeRepo = AppDependencies.bridge;
  StreamSubscription<BridgeEvent>? _bridgeEventSub;
  bool _peerConnected = false;
  // Mount thủ công project (xem features/fsmount): mount trên máy này và trên máy phụ
  final FsmountRepository _fsmountRepo = AppDependencies.fsmount;
  StreamSubscription<void>? _fsmountSub;
  List<MountEntry> _localMounts = const [];
  List<MountEntry> _peerMounts = const [];
  bool _localMountsLoaded = false;
  bool _peerConfigured = false;
  // Thao tác mount đang gửi, khóa theo `local:<đường dẫn>` hoặc `peer:<đường dẫn>`
  final Set<String> _mountBusyKeys = {};
  String _peerHost = '';
  List<String> _peerModels = const [];
  Map<String, String> _peerLabels = const {};
  // Conversation chạy trên máy phụ: không nằm trong danh sách của máy đang kết nối
  final Set<String> _peerSessionIds = {};

  /// Mức suy nghĩ (effort) do CLI của server hỗ trợ; rỗng cho tới khi có meta
  List<String> _effortLevels = const [];
  Map<String, int> _modelContextLimits = {};
  // Giới hạn context của model máy phụ (khóa đã có tiền tố `peer:`)
  Map<String, int> _peerContextLimits = {};
  final List<String> _availableAgents = defaultAgents;
  // Quota theo provider, lấy qua REST đúng màn hình đang mở (xem `_refreshQuota`)
  final Map<String, QuotaReport> _quotaReports = {};
  // Yêu cầu quota mới nhất: kết quả của yêu cầu cũ hơn bị bỏ qua
  int _quotaRequestSeq = 0;
  // Phạm vi đã yêu cầu lần gần nhất (null: chưa yêu cầu)
  String? _quotaFetchedScope;
  Map<String, ChatTurnStreamState> _activeStreams = {};
  // Provider (claude-cli / agy) của các cuộc chat vừa gửi, dùng khi session chưa có trong snapshot
  final Map<String, String> _sourceByConversation = {};

  ProjectWorkspace? _activeChatProject;
  String _selectedAgent = 'Coordinator';
  String _selectedModel = 'claude-cli:claude-sonnet-5-5';
  // Model người dùng đã chọn theo từng conversation ('__new__' cho cuộc chat mới chưa có id)
  final Map<String, String> _modelBySession = {};
  bool _isNewConversationMode = false;
  bool _isSendingPrompt = false;

  /// Lượt gửi đang chờ máy chủ gắn conversation id (chỉ khi gửi vào conversation chưa có id).
  /// Stream đầu tiên khớp lượt này mới được chuyển khung chat sang conversation đó.
  PendingNewConversation? _pendingNewConversation;

  /// Tin nhắn vừa gửi từ app, theo khóa đích (id conversation, hoặc `pending_optimistic` khi chưa có).
  /// Hiện ngay trên khung chat; máy chủ xác nhận thì giữ nguyên, lỗi thì có thử lại/huỷ.
  Map<String, List<OutgoingMessage>> _outgoing = {};

  /// Rail hội thoại được ghim (mở rộng hẳn) trên desktop; mặc định hiện sidebar
  bool _showDesktopSidebar = true;
  bool _railHovered = false;

  /// File đang mở ở vùng xem file bên trái của chế độ split
  String? _viewerFilePath;
  String? _lastDownloadedFilePath;

  String? _selectedSessionId;
  bool _isLoading = true;
  String _searchQuery = '';
  final Set<String> _expandedProjects = {};

  /// Đang gửi lệnh xóa: hiện "Đang xóa…" và khóa menu (chống bấm đúp)
  final Set<String> _deletingSessionIds = {};
  final Set<String> _deletingProjectNames = {};

  /// Đang gửi lệnh ghim/bỏ ghim: hiện "Đang ghim…" và khóa menu (chống bấm đúp)
  final Set<String> _pinningSessionIds = {};
  final Set<String> _pinningProjectNames = {};

  StreamSubscription<List<ConversationSession>>? _sessionsListSub;
  StreamSubscription<ServerMeta>? _metaSub;
  StreamSubscription<Map<String, ChatTurnStreamState>>? _activeStreamsSub;
  StreamSubscription<String>? _sessionRemovedSub;
  StreamSubscription<ChatTurnStreamState>? _chatStreamSub;

  /// Các cập nhật stream chờ gộp: mỗi conversation chỉ giữ bản mới nhất
  final Map<String, ChatTurnStreamState> _pendingStreamStates = {};
  Timer? _streamFlushTimer;

  /// Gộp cập nhật streaming tối đa 10 lần/giây. Mỗi lần setState dựng lại cả dashboard,
  /// nên gửi theo từng chunk làm GPU/CPU tăng theo số chunk thay vì theo số hiển thị.
  static const Duration _streamFlushEvery = Duration(milliseconds: 100);
  StreamSubscription<bool>? _socketStatusSub;
  StreamSubscription<ConversationSession>? _sessionUpdateSub;
  StreamSubscription<List<ProjectWorkspace>>? _projectsSub;
  StreamSubscription<void>? _quotasSub;
  StreamSubscription<ConversationSession>? _filesChangeSub;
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
  // Conversation đang tải chi tiết (lịch sử bước) và conversation tải lỗi
  final Set<String> _detailLoadingIds = {};
  final Set<String> _detailFailedIds = {};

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
  String? _currentConversationRoom;

  @override
  void initState() {
    super.initState();
    _bindRealtimeSocketStreams();
    _bindPeerStreams();
    // Sau khung hình đầu: tải dữ liệu và mở màn kiểm tra cài đặt không chạy trong pha build
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_initEnvironmentAndLoad());
        unawaited(_refreshPeer());
      }
    });
  }

  @override
  void dispose() {
    _sessionsListSub?.cancel();
    _metaSub?.cancel();
    _activeStreamsSub?.cancel();
    _sessionRemovedSub?.cancel();
    _chatStreamSub?.cancel();
    _streamFlushTimer?.cancel();
    _socketStatusSub?.cancel();
    _sessionUpdateSub?.cancel();
    _projectsSub?.cancel();
    _quotasSub?.cancel();
    _retrySub?.cancel();
    _scheduleSub?.cancel();
    _retryDecisionSub?.cancel();
    _scheduleResultSub?.cancel();
    _filesChangeSub?.cancel();
    _bridgeEventSub?.cancel();
    _fsmountSub?.cancel();
    if (_currentConversationRoom != null) {
      _sessionsRepo.leaveConversation(_currentConversationRoom!);
    }
    _panelHeaderNotifier.dispose();
    _exploreTargetNotifier.dispose();
    super.dispose();
  }

  /// Tương tác đang chờ của phiên đang chọn (câu hỏi AI, câu hỏi/kế hoạch Claude). Không hỏi định kỳ:
  /// gọi khi phiên đổi, khi tải danh sách, và khi server báo `session:update` cho phiên này.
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
        session != null &&
        (session.source == 'claude-cli' ||
            (isPeerModel(_effectiveModel) &&
                _sourceFromModel(_effectiveModel) == 'claude-cli'));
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
      _sessionsRepo.requestSync();
    }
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
        },
      ),
    );
  }

  void _setupFileChangesListener() {
    // Cancel listener cũ nếu có
    _filesChangeSub?.cancel();

    final activeSession = _activeSession;
    if (activeSession == null) {
      // Leave room cũ nếu không có active session
      if (_currentConversationRoom != null) {
        _sessionsRepo.leaveConversation(_currentConversationRoom!);
        _currentConversationRoom = null;
      }
      return;
    }

    // Leave room cũ nếu đổi sang conversation khác
    if (_currentConversationRoom != activeSession.id) {
      if (_currentConversationRoom != null) {
        _sessionsRepo.leaveConversation(_currentConversationRoom!);
      }
      // Join room mới
      _sessionsRepo.joinConversation(activeSession.id);
      _currentConversationRoom = activeSession.id;
    }

    // Lắng nghe file changes từ server
    _filesChangeSub = _sessionsRepo.filesChangeStream.listen((updatedSession) {
      if (!mounted) return;
      // Update session data khi nhận file changes
      setState(() {
        final idx = _sessions.indexWhere((s) => s.id == updatedSession.id);
        if (idx >= 0) {
          _sessions[idx] = updatedSession;
        }
      });
    });
  }

  /// Splash kiểm tra cài đặt trên server đang chọn; thiếu mục nào thì mở wizard cài đặt.
  /// Gọi khi mở app. Khi đổi IP từ màn Cài đặt, màn đó đã tự mở luồng (xem `ServerConfigSection`)
  /// nên chỉ mở lại khi địa chỉ này chưa được kiểm tra.
  Future<void> _runSetupCheck() async {
    if (!mounted) return;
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
      setState(() {
        _isSocketLive = connected;
        if (connected) {
          _isRemoteConnected = true;
          // Đồng bộ lại toàn bộ snapshot ngay khi kết nối lại sau restart
          _refreshSessions(silent: true);
          // Kết nối lại: lấy lại trạng thái đếm ngược của conversation đang mở (không dựa vào event đã lỡ)
          _refreshRetryState();
        }
      });
      if (connected) {
        _resyncSelectedConversation();
        unawaited(_refreshActiveGitStatus(force: true));
      }
    });

    // Lắng nghe cập nhật granular cho từng conversation riêng lẻ
    _sessionUpdateSub = _sessionsRepo.sessionUpdateStream.listen((
      updatedSession,
    ) {
      if (!mounted) return;
      _handleSessionUpdate(updatedSession);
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

    // Lắng nghe cập nhật Model Quotas độc lập
    // Server báo quota đổi: tải lại quota của màn đang mở
    _quotasSub = _sessionsRepo.quotasChangedStream.listen((_) {
      if (!mounted) return;
      unawaited(_refreshQuota());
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

    _sessionsListSub = _sessionsRepo.sessionsListStream.listen((list) {
      if (!mounted) return;
      _applySessionsList(list);
    });

    _metaSub = _sessionsRepo.metaStream.listen((meta) {
      if (!mounted) return;
      _applyServerMeta(meta);
    });

    _activeStreamsSub = _sessionsRepo.activeStreamsStream.listen((streams) {
      if (!mounted) return;
      _applyActiveStreams(streams);
    });

    _sessionRemovedSub = _sessionsRepo.sessionRemovedStream.listen((id) {
      if (!mounted) return;
      _applySessionRemoved(id);
    });

    _chatStreamSub = _chatRepo.chatStream.listen((streamState) {
      if (!mounted) return;
      _pendingStreamStates[streamState.conversationId] = streamState;
      // Kết thúc lượt thì áp dụng ngay (không chờ nhịp gộp), để trạng thái đúng tức thời
      if (!streamState.isRunning) {
        _flushChatStreams();
        return;
      }
      _streamFlushTimer ??= Timer(_streamFlushEvery, _flushChatStreams);
    });
  }

  /// Áp dụng các cập nhật stream đã gộp trong một lần setState
  void _flushChatStreams() {
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
    if (!mounted || _pendingStreamStates.isEmpty) return;
    final batch = List<ChatTurnStreamState>.of(_pendingStreamStates.values);
    _pendingStreamStates.clear();
    setState(() {
      for (final streamState in batch) {
        _activeStreams = {
          ..._activeStreams,
          streamState.conversationId: streamState,
        };
        // Chuyển sang conversation thật khi stream CỦA LƯỢT VỪA GỬI (pending_optimistic) đã có id.
        // Chỉ nhận stream khớp prompt và không thuộc conversation đã có lúc gửi: stream của conversation
        // khác đang chạy không được kéo khung chat đi. Người dùng đã tự chọn conversation khác thì không đổi.
        final pendingNew = _pendingNewConversation;
        if (pendingNew != null &&
            (_isNewConversationMode || _selectedSessionId == null) &&
            _activeStreams.containsKey('pending_optimistic') &&
            matchesPendingNewConversation(
              pending: pendingNew,
              conversationId: streamState.conversationId,
              streamPrompt: streamState.userPrompt,
              isRunning: streamState.isRunning,
            )) {
          _pendingNewConversation = null;
          _isNewConversationMode = false;
          _selectedSessionId = streamState.conversationId;
          _activeStreams = Map<String, ChatTurnStreamState>.from(_activeStreams)
            ..remove('pending_optimistic');
        }
      }
    });
  }

  /// Cập nhật một conversation duy nhất mà không ghi đè làm mất các conversation cũ
  void _handleSessionUpdate(ConversationSession updated) {
    if (updated.id == _activeSession?.id) _refreshActiveInteractions();
    setState(() {
      final existingIndex = _sessions.indexWhere((s) => s.id == updated.id);
      if (existingIndex >= 0) {
        final existing = _sessions[existingIndex];
        final mergedFiles = _mergeFilesTouched(
          existing.filesTouched,
          updated.filesTouched,
        );
        final mergedLanes = _carryLanes(existing.subagentLanes, updated);
        final mergedMembers = _carryMergedMembers(
          existing.mergedMembers,
          updated,
        );

        final finalSteps = preserveOlderSteps(existing.steps, updated.steps);

        final merged = updated.copyWith(
          steps: finalSteps,
          filesTouched: mergedFiles,
          subagentLanes: mergedLanes,
          mergedMembers: mergedMembers,
        );

        _sessions[existingIndex] = merged;
      } else {
        // Conversation mới tinh vừa được tạo trên server!
        _sessions.insert(0, updated);
      }

      // Sắp xếp các session theo updatedAt mới nhất lên đầu
      _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

      // Cập nhật lại số lượng sessionCount, runningCount và tổng token dự án
      final pIndex = _projects.indexWhere((p) => p.name == updated.projectName);
      if (pIndex >= 0) {
        final p = _projects[pIndex];
        final projectSessions = _sessions
            .where((s) => s.projectName == p.name)
            .toList();
        final count = projectSessions.length;
        final running = projectSessions
            .where((s) => s.status == AgentStatus.running)
            .length;
        var sumIn = 0;
        var sumOut = 0;
        for (final s in projectSessions) {
          sumIn += s.totalInputTokens;
          sumOut += s.totalOutputTokens;
          for (final l in s.subagentLanes) {
            if (l.spawned && l.id != 'Coordinator') {
              sumIn += l.totalInputTokens;
              sumOut += l.totalOutputTokens;
            }
          }
        }
        _projects[pIndex] = p.copyWith(
          sessionCount: count,
          runningCount: running,
          lastActiveAt: updated.updatedAt,
          totalInputTokens: sumIn > p.totalInputTokens
              ? sumIn
              : p.totalInputTokens,
          totalOutputTokens: sumOut > p.totalOutputTokens
              ? sumOut
              : p.totalOutputTokens,
        );
        if (_activeChatProject?.name == p.name) {
          _activeChatProject = _projects[pIndex];
        }
      }

      if (_selectedSessionId == updated.id) {
        if (updated.isInterrupted ||
            updated.status == AgentStatus.interrupted ||
            updated.status == AgentStatus.completed) {
          _isSendingPrompt = false;
        }
        _syncDefaultSelections();
      }
    });
    if (updated.id == _activeSession?.id ||
        updated.projectPath == _resolveActiveGitProjectPath()) {
      unawaited(
        _refreshActiveGitStatus(
          force: updated.status != AgentStatus.running,
        ),
      );
    }
  }

  /// Lane của session: khi server đã dựng đầy đủ (`lanesLoaded`) thì lấy đúng danh sách đó, kể cả
  /// rỗng (lượt không gọi subagent). Snapshot gọn không mang lane: giữ lane cũ, nhưng khi session đã
  /// dừng thì không giữ trạng thái đang chạy của lane cũ.
  List<SubagentLane> _carryLanes(
    List<SubagentLane> existing,
    ConversationSession incoming,
  ) {
    if (incoming.lanesLoaded || incoming.subagentLanes.isNotEmpty) {
      return incoming.subagentLanes;
    }
    if (incoming.status == AgentStatus.running) return existing;
    return [for (final lane in existing) lane.settledFor(incoming.status)];
  }

  /// Danh sách thành viên ghép của session: giữ lại bản đã nạp khi snapshot gọn chưa mang chi tiết
  List<MergedMemberSummary> _carryMergedMembers(
    List<MergedMemberSummary> existing,
    ConversationSession incoming,
  ) {
    if (incoming.lanesLoaded || incoming.mergedMembers.isNotEmpty) {
      return incoming.mergedMembers;
    }
    if (incoming.status == AgentStatus.running) return existing;
    return [
      for (final m in existing)
        m.status == AgentStatus.running
            ? m.copyWith(status: incoming.status)
            : m,
    ];
  }

  /// Gộp danh sách session mới với dữ liệu đã nạp (steps, files, lanes) của session cũ
  List<ConversationSession> _mergeSessionList(
    List<ConversationSession> incoming,
  ) {
    final merged = <ConversationSession>[];
    for (final s in incoming) {
      final existing = _sessions.where((old) => old.id == s.id).firstOrNull;
      if (existing == null) {
        merged.add(s);
        continue;
      }
      final mergedFiles = _mergeFilesTouched(
        existing.filesTouched,
        s.filesTouched,
      );
      final mergedLanes = _carryLanes(existing.subagentLanes, s);
      final mergedMembers = _carryMergedMembers(existing.mergedMembers, s);
      final steps = preserveOlderSteps(existing.steps, s.steps);
      merged.add(
        s.copyWith(
          steps: steps,
          filesTouched: mergedFiles,
          subagentLanes: mergedLanes,
          mergedMembers: mergedMembers,
        ),
      );
    }
    // Conversation của máy phụ không nằm trong danh sách này: giữ lại khi danh sách local được làm mới
    for (final existing in _sessions) {
      if (_peerSessionIds.contains(existing.id) &&
          !merged.any((m) => m.id == existing.id)) {
        merged.add(existing);
      }
    }
    // Server trả tối đa 500 conversation: khi đạt giới hạn thì giữ lại các session cũ để không mất lịch sử
    if (incoming.length >= 500) {
      for (final existing in _sessions) {
        if (!merged.any((s) => s.id == existing.id)) {
          merged.add(existing);
        }
      }
    }
    merged.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return merged;
  }

  /// `sessions:list`: danh sách conversation (không kèm steps)
  void _applySessionsList(List<ConversationSession> list) {
    setState(() {
      _isRemoteConnected = true;
      _sessions = _mergeSessionList(list);
      _isLoading = false;
      _syncDefaultSelections();
    });
    // Conversation được app tự chọn (lần đầu mở app) chưa có steps: tải chi tiết như khi người dùng bấm chọn
    if (needsDetailForSelection(
      selectedId: _selectedSessionId,
      isNewConversationMode: _isNewConversationMode,
      sessions: _sessions,
      loadingIds: _detailLoadingIds,
      failedIds: _detailFailedIds,
    )) {
      _loadFullSessionDetail(_selectedSessionId!);
    }
    _syncExploreTarget();
    _refreshActiveInteractions();
    // Setup file changes listener và join conversation room
    _setupFileChangesListener();
  }

  /// `meta:update`: máy chủ, project, danh sách model
  void _applyServerMeta(ServerMeta meta) {
    setState(() {
      _isRemoteConnected = true;
      _remoteHostName = meta.hostname;
      _serverWorkspaceRoot = meta.workspaceRoot;
      _serverHomeDir = meta.homeDir;
      if (meta.lanIps.isNotEmpty) {}
      _projects = meta.projects;
      if (_activeChatProject != null) {
        _activeChatProject = _projects.firstWhere(
          (p) => p.name == _activeChatProject!.name,
          orElse: () => _activeChatProject!,
        );
      }
      if (meta.availableModels.isNotEmpty) {
        _localModels = meta.availableModels;
        _localLabels = meta.modelLabels;
        _recomputeModels();
        _effortLevels = meta.effortLevels;
        _modelContextLimits = meta.modelContextLimits;
      }
      _syncDefaultSelections();
    });
  }

  /// `streams:update`: danh sách đầy đủ các lượt đang chạy trên server
  void _applyActiveStreams(Map<String, ChatTurnStreamState> incoming) {
    setState(() {
      // Chỉ giữ lại stream 'pending_optimistic' (lượt vừa gửi, chờ server gán conversation id).
      // Stream của conversation thật mà server không còn liệt kê nghĩa là lượt đã xong hoặc đã mất
      // khi socket rớt — giữ lại sẽ làm UI kẹt ở trạng thái "đang trả lời".
      final mergedStreams = Map<String, ChatTurnStreamState>.from(incoming);
      final pendingOptimistic = _activeStreams['pending_optimistic'];
      if (pendingOptimistic != null &&
          pendingOptimistic.isRunning &&
          !mergedStreams.containsKey('pending_optimistic')) {
        mergedStreams['pending_optimistic'] = pendingOptimistic;
      }
      for (final entry in _activeStreams.entries) {
        if (entry.key == 'pending_optimistic' ||
            mergedStreams.containsKey(entry.key)) {
          continue;
        }
        if (entry.value.isRunning && entry.key == _selectedSessionId) {
          _isSendingPrompt = false;
        }
      }
      _activeStreams = mergedStreams;
      // Nếu session đang chọn đã hoàn tất hoặc bị gián đoạn, mở khóa composer
      final curActive = _sessions
          .where((s) => s.id == _selectedSessionId)
          .firstOrNull;
      if (curActive != null &&
          (curActive.isInterrupted ||
              curActive.status == AgentStatus.interrupted ||
              curActive.status == AgentStatus.completed)) {
        _isSendingPrompt = false;
      }
      _syncDefaultSelections();
    });
  }

  bool _isSessionRunningNow(ConversationSession session) {
    return !session.isInterrupted &&
        (session.status == AgentStatus.running ||
            _activeStreams[session.id]?.isRunning == true);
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
    final sessions = await _sessionsRepo.fetchRemoteSessions(_serverAddress);
    if (!mounted || sessions == null) return;
    _applySessionsList(sessions);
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
      _sessionsRepo.fetchRemoteSessions(_serverAddress),
      _sessionsRepo.fetchRemoteMeta(_serverAddress),
    ]);
    if (!mounted) return;
    final sessions = results[0] as List<ConversationSession>?;
    final meta = results[1] as ServerMeta?;
    if (meta != null) _applyServerMeta(meta);
    if (sessions != null) _applySessionsList(sessions);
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

  /// Menu "⋯" của project: mọi thao tác trên hàng tiêu đề gom vào đây (mount, conversation mới, Git, xóa)
  Widget _buildProjectMenu(
    BuildContext context,
    ProjectWorkspace project, {
    required bool closeDrawerOnTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final deleting = _deletingProjectNames.contains(project.name);
    final pinning = _pinningProjectNames.contains(project.name);
    final mount = _mountMenuInfo(project);
    final mountBusy =
        mount != null &&
        _mountBusyKeys.contains(
          '${mount.peer ? 'peer' : 'local'}:${project.path}',
        );
    final busyLabel = deleting
        ? 'Đang xóa…'
        : pinning
        ? (project.pinned ? 'Đang bỏ ghim…' : 'Đang ghim…')
        : mountBusy
        ? 'Đang xử lý…'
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
                  case 'mount':
                    if (mount != null) {
                      unawaited(_toggleProjectMount(project, peer: mount.peer));
                    }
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
                if (mount != null)
                  PopupMenuItem<String>(
                    key: const Key('sidebar-project-mount'),
                    value: 'mount',
                    enabled: mount.enabled,
                    child: Tooltip(
                      message: mount.enabled ? '' : mount.reason,
                      child: row(
                        mount.label.startsWith('Gỡ')
                            ? Icons.cloud_off_outlined
                            : Icons.cloud_upload_outlined,
                        mount.label,
                      ),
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

  /// Menu "⋯" của một conversation trong sidebar: ghim/bỏ ghim và xóa.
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
              enabled: !_isSessionRunningNow(session),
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
                if (value == 'pin') _togglePinSession(session);
                if (value == 'delete') _deleteConversation(session);
              },
              itemBuilder: (context) => [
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
                      Text(
                        session.pinned ? 'Bỏ ghim' : 'Ghim lên đầu project',
                      ),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  key: const Key('sidebar-delete-conversation'),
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

  /// `session:removed`: conversation đã bị xoá khỏi đĩa
  void _applySessionRemoved(String id) {
    setState(() {
      _sessions = _sessions.where((s) => s.id != id).toList();
    });
  }

  /// Sau khi socket kết nối lại: server đã mất room và các sự kiện đã bỏ lỡ, nên join lại room
  /// và tải lại chi tiết conversation đang chọn để steps, lanes, trạng thái khớp với server.
  void _resyncSelectedConversation() {
    final id = _selectedSessionId;
    if (id == null || _isNewConversationMode) return;
    if (_currentConversationRoom == id) {
      _sessionsRepo.joinConversation(id);
    }
    _loadFullSessionDetail(id);
  }

  Future<void> _loadFullSessionDetail(String sessionId) async {
    if (mounted) {
      setState(() {
        _detailLoadingIds.add(sessionId);
        _detailFailedIds.remove(sessionId);
      });
    }
    try {
      await _fetchFullSessionDetail(sessionId);
    } finally {
      if (mounted) setState(() => _detailLoadingIds.remove(sessionId));
    }
  }

  Future<void> _fetchFullSessionDetail(String sessionId) async {
    // Conversation của máy phụ không có trên server máy chính: lấy chi tiết qua cầu nối
    if (_peerSessionIds.contains(sessionId)) {
      await _loadPeerSession(sessionId);
      return;
    }
    final detailed = await _sessionsRepo.fetchSessionDetail(
      address: _serverAddress,
      sessionId: sessionId,
    );
    if (!mounted) return;
    if (detailed == null) {
      setState(() => _detailFailedIds.add(sessionId));
      return;
    }
    setState(() {
      final idx = _sessions.indexWhere((s) => s.id == sessionId);
      if (idx >= 0) {
        final existing = _sessions[idx];
        _sessions[idx] = detailed.copyWith(
          steps: preserveOlderSteps(existing.steps, detailed.steps),
          filesTouched: _mergeFilesTouched(
            existing.filesTouched,
            detailed.filesTouched,
          ),
        );
      }
    });
  }

  Future<void> _initEnvironmentAndLoad() async {
    setState(() => _isLoading = true);
    _connectionRepo.connectSocket(_serverAddress);
    unawaited(_refreshQuota());
    unawaited(_refreshLocalMounts());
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

    // Socket chưa kết nối: đọc các phần qua HTTP
    final results = await Future.wait([
      _sessionsRepo.fetchRemoteSessions(_serverAddress),
      _sessionsRepo.fetchRemoteMeta(_serverAddress),
      _sessionsRepo.fetchRemoteStreams(_serverAddress),
    ]);
    if (!mounted) return;
    final sessions = results[0] as List<ConversationSession>?;
    final meta = results[1] as ServerMeta?;
    final streams = results[2] as Map<String, ChatTurnStreamState>?;
    if (sessions == null && meta == null) {
      setState(() {
        _isRemoteConnected = false;
        _isLoading = false;
      });
      return;
    }
    if (meta != null) _applyServerMeta(meta);
    if (streams != null) _applyActiveStreams(streams);
    if (sessions != null) _applySessionsList(sessions);
  }

  /// Model mặc định theo provider: ưu tiên model đầu tiên cùng provider (Claude mặc định là Sonnet 5.5)
  String _defaultModelFor(String source) {
    const claudeDefault = 'claude-cli:claude-sonnet-5-5';
    final sameProvider = _availableModels
        .where((m) => _sourceFromModel(m) == source)
        .toList();
    final pool = sameProvider.isNotEmpty ? sameProvider : _availableModels;
    if (pool.isEmpty) {
      return source == 'codex' ? 'codex:' : claudeDefault;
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
    for (final step in session.steps.reversed) {
      if (step.model.isNotEmpty) {
        raw = step.model;
        break;
      }
    }
    if (raw.isEmpty) return null;
    if (session.source == 'agy') {
      final candidate = 'agy:$raw';
      return _availableModels.contains(candidate) ? candidate : null;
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
    // Model máy phụ: provider là provider của model trên máy đó
    if (isPeerModel(model)) return _sourceFromModel(remoteModelId(model));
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
    // Session của claude-cli và codex chỉ dùng agent Coordinator
    if (session.source == 'claude-cli' || session.source == 'codex') {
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
        (isPeerModel(historyModel) ||
            _sourceFromModel(historyModel) == provider)) {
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

    // Conversation máy phụ luôn chọn model của máy phụ (lịch sử có thể cho model máy chính)
    final openIsPeer =
        !_isNewConversationMode &&
        _selectedSessionId != null &&
        _peerSessionIds.contains(_selectedSessionId);
    if (openIsPeer && !isPeerModel(_selectedModel)) {
      final peerDefault = _peerDefaultFor(provider);
      if (peerDefault.isNotEmpty) _selectedModel = peerDefault;
    }

    // Đồng bộ agent dựa trên session
    _selectedAgent = _getAgentForSession(currentSess);

    if (_activeChatProject == null && _projects.isNotEmpty) {
      if (currentSess != null) {
        _activeChatProject = _projects.firstWhere(
          (p) => p.name == currentSess.projectName,
          orElse: () => _projects.first,
        );
      } else {
        _activeChatProject = _projects.first;
      }
    }
  }

  // ───── Máy phụ qua cầu nối ─────

  /// Hợp model và nhãn của máy đang kết nối với model của máy phụ
  void _recomputeModels() {
    _availableModels = mergeModelLists(_localModels, _peerModels);
    _modelLabels = {..._localLabels, ..._peerLabels};
  }

  /// Model dùng để gửi. Conversation chạy trên máy phụ luôn dùng đúng model máy phụ đã chạy nó,
  /// không đổi sang model cục bộ.
  String get _sendModel {
    final cid = _selectedSessionId;
    if (!_isNewConversationMode &&
        cid != null &&
        _peerSessionIds.contains(cid)) {
      // Model người dùng vừa chọn trong menu (kèm mức suy nghĩ) là model máy phụ thì dùng nó
      if (isPeerModel(_effectiveModel)) return _effectiveModel;
      final remembered = _activeSession?.selectedModel ?? '';
      if (isPeerModel(remembered)) return remembered;
      final fallback = _peerDefaultFor(_activeSource);
      if (fallback.isNotEmpty) return fallback;
    }
    return _effectiveModel;
  }

  /// Model máy phụ mặc định cho provider (mức Medium của nhóm đầu tiên). Rỗng nếu máy phụ chưa có model.
  String _peerDefaultFor(String source) {
    final peers = [
      for (final m in _availableModels)
        if (isPeerModel(m) && _sourceFromModel(m) == source) m,
    ];
    if (peers.isEmpty) return '';
    return peers.firstWhere(
      (m) => m.endsWith('-$kDefaultModelEffort'),
      orElse: () => peers.first,
    );
  }

  void _bindPeerStreams() {
    _fsmountSub?.cancel();
    _fsmountSub = _fsmountRepo.changes.listen((_) {
      if (!mounted) return;
      unawaited(_refreshLocalMounts());
    });
    _bridgeEventSub = _bridgeRepo.watchEvents().listen((event) {
      if (!mounted) return;
      final data = event.data;
      if (data is! Map<String, dynamic>) return;
      switch (event.name) {
        case 'bridge:status':
          _onPeerStatus(BridgeStatus.fromJson(data));
        case 'bridge:session:update':
          _handlePeerSession(data);
        case 'bridge:fsmount:update':
          unawaited(_refreshPeerMounts());
      }
    });
  }

  /// Đọc trạng thái cầu nối khi mở màn hình
  Future<void> _refreshPeer() async {
    final status = await _bridgeRepo.fetchStatus(_serverAddress);
    if (!mounted) return;
    _onPeerStatus(status);
  }

  void _onPeerStatus(BridgeStatus status) {
    final wasConnected = _peerConnected;
    setState(() {
      _peerConnected = status.connected;
      _peerConfigured = status.url.isNotEmpty;
    });
    // Vừa kết nối (hoặc kết nối lại): lấy lại model, conversation và mount của máy phụ
    if (status.connected && !wasConnected) {
      unawaited(_loadPeerData());
      unawaited(_refreshPeerMounts());
    } else if (!status.connected && wasConnected && isPeerQuotaScope(_quotaScope)) {
      unawaited(_refreshQuota());
    }
  }

  /// Đọc danh sách mount trên máy đang kết nối. Không polling: làm mới khi có sự kiện hoặc sau thao tác.
  Future<void> _refreshLocalMounts() async {
    final res = await _fsmountRepo.listLocal(_serverAddress);
    if (!mounted || !res.ok) return;
    setState(() {
      _localMounts = res.mounts;
      _localMountsLoaded = true;
    });
  }

  /// Đọc danh sách mount trên máy phụ (chỉ khi đang kết nối)
  Future<void> _refreshPeerMounts() async {
    if (!_peerConnected) return;
    final res = await _fsmountRepo.listPeer(_serverAddress);
    if (!mounted || !res.ok) return;
    setState(() {
      _peerMounts = res.mounts;
    });
  }

  Future<void> _refreshMounts() async {
    await Future.wait([_refreshLocalMounts(), _refreshPeerMounts()]);
  }

  /// Bấm icon mount của project. Máy chính (`peer: true`): mount lên máy phụ nếu chưa gắn, gỡ nếu đang gắn.
  /// Máy phụ (`peer: false`, project mount trên máy này): chỉ gỡ khi đang gắn, không tự mount.
  /// Icon chỉ đổi khi máy chủ xác nhận, sau đó đọc lại danh sách để đối soát.
  Future<void> _toggleProjectMount(
    ProjectWorkspace project, {
    required bool peer,
  }) async {
    final key = '${peer ? 'peer' : 'local'}:${project.path}';
    if (_mountBusyKeys.contains(key)) return;
    final MountAction action;
    if (peer) {
      final entry = findMountForProject(_peerMounts, project.path);
      action = mountActionFor(mountStateOf(entry));
    } else {
      final entry = findMountAt(_localMounts, project.path);
      final localAction = localMountToggleAction(mountStateOf(entry));
      if (localAction == null) return; // chưa gắn: máy phụ không tự mount
      action = localAction;
    }
    setState(() => _mountBusyKeys.add(key));
    final MountActionResult res;
    if (peer) {
      res = action == MountAction.mount
          ? await _fsmountRepo.mountPeer(
              _serverAddress,
              projectPath: project.path,
            )
          : await _fsmountRepo.unmountPeer(
              _serverAddress,
              projectPath: project.path,
            );
    } else {
      res = await _fsmountRepo.unmountLocal(
        _serverAddress,
        mountPoint: project.path,
      );
    }
    if (!mounted) return;
    setState(() => _mountBusyKeys.remove(key));
    if (!res.ok) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            action == MountAction.mount
                ? 'Không mount được: ${res.error}'
                : 'Không gỡ được mount: ${res.error}',
          ),
          backgroundColor: context.scheme.error,
        ),
      );
    } else if (!peer) {
      // Mount trên máy này đổi: đồng bộ lại danh sách project (khóa khung chat theo trạng thái mount)
      _sessionsRepo.requestSync();
    }
    await _refreshMounts();
  }

  /// Icon mount của một hàng project. Project mount trên máy này: chỉ gỡ khi đang gắn. Project thường:
  /// mount / gỡ lên máy phụ qua cầu nối, khi máy phụ đang kết nối (không cần đã tải được danh sách).
  /// Thông tin mục mount/gỡ mount trong menu "⋯" của project. `null` khi không có máy phụ để mount.
  /// Cùng quy tắc với nút mount cũ: máy chính chỉ gỡ được ở điểm mount, máy phụ mount/gỡ khi đã kết nối.
  ({String label, bool enabled, bool peer, String reason})? _mountMenuInfo(
    ProjectWorkspace project,
  ) {
    if (project.isMount) {
      final MountState state = _localMountsLoaded
          ? mountStateOf(findMountAt(_localMounts, project.path))
          : (project.mountLive ? MountState.mounted : MountState.unmounted);
      return (
        label: _mountLabel(state),
        enabled: localMountToggleAction(state) != null,
        peer: false,
        reason: 'Chỉ máy chính mount project lên đây. Ở đây chỉ gỡ khi đang gắn.',
      );
    }
    if (!_peerConfigured) return null;
    final MountState state = mountStateOf(
      findMountForProject(_peerMounts, project.path),
    );
    return (
      label: _mountLabel(state),
      enabled: peerMountToggleEnabled(peerConnected: _peerConnected),
      peer: true,
      reason: 'Máy phụ chưa kết nối',
    );
  }

  String _mountLabel(MountState state) => switch (state) {
    MountState.unmounted => 'Mount project này',
    MountState.mounted => 'Gỡ mount',
    MountState.disconnected => 'Gỡ mount (máy gốc mất kết nối)',
  };

  /// Model và conversation của máy phụ. Khi mất kết nối thì giữ dữ liệu đã có để chọn lại được.
  Future<void> _loadPeerData() async {
    final meta = await _bridgeRepo.fetchPeerMeta(_serverAddress);
    if (!mounted) return;
    if (meta.ok) {
      setState(() {
        _peerHost = meta.hostname.isNotEmpty ? meta.hostname : _peerHost;
        _peerModels = [for (final m in meta.models) toPeerModelId(m)];
        _peerLabels = peerModelLabels(
          remoteModels: meta.models,
          remoteLabels: meta.labels,
        );
        _peerContextLimits = {
          for (final e in meta.contextLimits.entries)
            toPeerModelId(e.key): e.value,
        };
        _recomputeModels();
        // Conversation đang mở có thể dùng model máy phụ vừa có: chọn lại theo lịch sử
        _syncDefaultSelections();
      });
    }
    final raw = await _bridgeRepo.fetchPeerSessions(_serverAddress);
    if (!mounted) return;
    _upsertPeerSessions([
      for (final json in raw)
        ConversationSession.fromJson(asPeerSessionJson(json)),
    ]);
    // Quota đang hiện là của máy phụ (model máy phụ đang chọn): tải lại sau khi máy phụ kết nối
    if (isPeerQuotaScope(_quotaScope)) unawaited(_refreshQuota());
  }

  /// Thêm hoặc cập nhật conversation của máy phụ. Giữ steps đã tải khi bản mới không kèm steps.
  void _upsertPeerSessions(List<ConversationSession> incoming) {
    if (incoming.isEmpty || !mounted) return;
    setState(() {
      final next = [..._sessions];
      for (final raw in incoming) {
        if (raw.id.isEmpty) continue;
        // Conversation vẫn thuộc workspace của máy này (server đã chuyển về project); chỉ gắn tag máy phụ
        final s = raw.copyWith(title: peerSessionTitle(title: raw.title));
        _peerSessionIds.add(s.id);
        final index = next.indexWhere((x) => x.id == s.id);
        if (index < 0) {
          next.add(s);
        } else {
          final existing = next[index];
          next[index] = s.copyWith(
            steps: s.steps.isEmpty ? existing.steps : s.steps,
          );
        }
      }
      next.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      _sessions = next;
      _syncDefaultSelections();
    });
    _syncExploreTarget();
  }

  /// `bridge:session:update` hoặc chi tiết conversation máy phụ
  void _handlePeerSession(Map<String, dynamic> data) {
    final session = ConversationSession.fromJson(asPeerSessionJson(data));
    _upsertPeerSessions([session]);
  }

  Future<void> _loadPeerSession(String cid) async {
    final json = await _bridgeRepo.fetchPeerSession(_serverAddress, id: cid);
    if (!mounted || json == null) return;
    _handlePeerSession(json);
  }

  /// Lượt gửi tới model máy phụ có tiếp tục một conversation của máy chính không (qua cầu nối)
  bool _isContinuingOnPeer(String model, String conversationId) =>
      isPeerModel(model) &&
      conversationId.isNotEmpty &&
      !_peerSessionIds.contains(conversationId);

  /// Gửi một lượt tới đúng đích theo model, dùng chung cho gửi mới và gửi lại tin lỗi:
  /// máy chính, tiếp tục conversation máy chính trên máy phụ, hoặc conversation trên máy phụ.
  Future<ChatSendResult> _dispatchPrompt({
    required String prompt,
    required String projectPath,
    required String conversationId,
    required String model,
    required List<ChatImageAttachment> images,
    required String agentName,
    required String clientMessageId,
  }) {
    // Model khác provider với conversation đang mở: lượt đi qua bàn giao (continuation) sang conversation
    // của provider đó. Conversation đích trả về được giao diện chuyển sang, như lượt tạo conversation mới.
    if (needsHandoff(
      model: model,
      conversationId: conversationId,
      conversationSource: _sourceOfConversation(conversationId),
      isPeerConversation: _peerSessionIds.contains(conversationId),
    )) {
      return _chatRepo.sendHandoffPrompt(
        address: _serverAddress,
        conversationId: conversationId,
        prompt: prompt,
        projectPath: projectPath,
        model: model,
        agentName: agentName,
        images: images,
        clientMessageId: clientMessageId,
      );
    }
    if (!isPeerModel(model)) {
      return _chatRepo.sendRemoteChatPrompt(
        address: _serverAddress,
        prompt: prompt,
        projectPath: projectPath,
        conversationId: conversationId,
        agentName: agentName,
        model: model,
        images: images,
        clientMessageId: clientMessageId,
      );
    }
    if (_isContinuingOnPeer(model, conversationId)) {
      return _continueOnPeer(
        prompt: prompt,
        projectPath: projectPath,
        conversationId: conversationId,
        model: model,
        images: images,
        agentName: agentName,
      );
    }
    return _sendToPeer(
      prompt: prompt,
      projectPath: projectPath,
      conversationId: conversationId,
      model: model,
      images: images,
    );
  }

  /// Gọi model trên máy phụ để tiếp tục thực thi một conversation đang có trên máy chính (qua cầu nối).
  Future<ChatSendResult> _continueOnPeer({
    required String prompt,
    required String projectPath,
    required String conversationId,
    required String model,
    required List<ChatImageAttachment> images,
    required String agentName,
  }) async {
    final res = await _bridgeRepo.continueConversation(
      _serverAddress,
      conversationId: conversationId,
      prompt: prompt,
      projectPath: projectPath,
      model: remoteModelId(model),
      agentName: agentName,
      images: [for (final image in images) image.toJson()],
    );
    if (!res.ok) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: res.error.isEmpty ? 'Máy phụ không nhận được lệnh' : res.error,
      );
    }
    return ChatSendResult(
      ok: true,
      conversationId: conversationId,
      projectPath: projectPath,
      source: res.source,
    );
  }

  /// Gửi lượt chat tới máy phụ qua cầu nối (prompt gửi nguyên văn).
  Future<ChatSendResult> _sendToPeer({
    required String prompt,
    required String projectPath,
    required String conversationId,
    required String model,
    required List<ChatImageAttachment> images,
  }) async {
    final res = await _bridgeRepo.sendPrompt(
      _serverAddress,
      prompt: prompt,
      projectPath: projectPath,
      conversationId: conversationId,
      model: remoteModelId(model),
      images: [for (final image in images) image.toJson()],
    );
    if (!res.ok || res.conversationId.isEmpty) {
      return ChatSendResult(
        ok: false,
        conversationId: '',
        projectPath: projectPath,
        error: res.error.isEmpty ? 'Máy phụ không nhận được lệnh' : res.error,
      );
    }
    // Thêm conversation vào danh sách ngay, để màn không hiện nhầm conversation khác trong lúc chờ
    final now = DateTime.now().toUtc().toIso8601String();
    _handlePeerSession({
      'id': res.conversationId,
      'title': prompt.isEmpty ? 'Lượt mới trên máy phụ' : prompt,
      'status': 'running',
      'createdAt': now,
      'updatedAt': now,
      'projectPath': projectPath,
      'selectedModel': remoteModelId(model),
      'source': res.source,
    });
    unawaited(_loadPeerSession(res.conversationId));
    return ChatSendResult(
      ok: true,
      conversationId: res.conversationId,
      projectPath: projectPath,
      source: res.source,
    );
  }

  /// Conversation đang mở, tra đúng theo id (không rơi về phần tử đầu như [_activeSession])
  ConversationSession? get _openConversationExact {
    final id = _selectedSessionId;
    if (_isNewConversationMode || id == null || id.isEmpty) return null;
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// [model] ghi đè model gửi (dùng khi chia sẻ lịch sử, nơi người dùng chọn model riêng).
  Future<void> _handleSendPrompt(
    String promptText,
    List<ChatImageAttachment> images, {
    String? model,
  }) async {
    // Lượt gửi vào conversation đang mở phải đi đúng project của conversation đó,
    // không theo dropdown project (có thể đang chọn project khác).
    final openConv = _openConversationExact;
    final targetProjectPath =
        (openConv != null && openConv.projectPath.isNotEmpty)
        ? openConv.projectPath
        : (_activeChatProject?.path ?? _serverWorkspaceRoot);
    final targetConvId = _isNewConversationMode
        ? ''
        : (_selectedSessionId ?? '');

    final optKey = targetConvId.isNotEmpty
        ? targetConvId
        : 'pending_optimistic';
    // Conversation đang có lượt chạy (ví dụ Claude đang chờ đáp án): không thay stream thật bằng bản lạc quan
    final runningNow = _activeStreams[optKey]?.isRunning == true;
    final effectiveModel = (model != null && model.isNotEmpty)
        ? model
        : _sendModel;
    final optProviderBase = _sourceFromModel(effectiveModel);
    final optProvider = isPeerModel(effectiveModel)
        ? '$kPeerModelPrefix$optProviderBase'
        : optProviderBase;
    final optState = ChatTurnStreamState(
      conversationId: optKey,
      projectPath: targetProjectPath,
      userPrompt: promptText.isNotEmpty
          ? promptText
          : 'Ảnh đính kèm (${images.length})',
      streamingText: '',
      isRunning: true,
      activeStepType: 'starting',
      startedAt: DateTime.now(),
      error: '',
      provider: optProvider,
      model: effectiveModel,
    );
    // Tin nhắn hiện ngay trên khung chat (đang gửi) trước khi máy chủ trả lời. Máy chính và máy phụ
    // dùng cùng cách này: chỉ đổi trạng thái khi máy chủ xác nhận (xem _settleOutgoing).
    final outgoing = OutgoingMessage(
      id: newOutgoingId(),
      text: promptText,
      images: images,
      targetKey: optKey,
      projectPath: targetProjectPath,
      model: effectiveModel,
      agentName: _selectedAgent,
      baselineCount: countMatchingUserSteps(
        promptText,
        _activeSession?.steps ?? const [],
      ),
      createdAt: DateTime.now(),
    );
    setState(() {
      _isSendingPrompt = true;
      if (!runningNow) {
        _activeStreams = {..._activeStreams, optKey: optState};
      }
      _addOutgoing(outgoing);
      if (targetConvId.isEmpty) {
        // Conversation mới: ghi lại các conversation đã có để không nhận nhầm stream của chúng
        _pendingNewConversation = PendingNewConversation(
          prompt: promptText,
          baselineIds: {..._sessions.map((s) => s.id), ..._activeStreams.keys},
        );
      }
    });

    final isContinuingLocalOnPeer = _isContinuingOnPeer(
      effectiveModel,
      targetConvId,
    );
    final result = await _dispatchPrompt(
      prompt: promptText,
      projectPath: targetProjectPath,
      conversationId: targetConvId,
      model: effectiveModel,
      images: images,
      agentName: _selectedAgent,
      clientMessageId: outgoing.id,
    );

    if (!mounted) return;
    setState(() => _isSendingPrompt = false);
    _settleOutgoing(outgoing, result);

    if (result.ok) {
      setState(() {
        _pendingNewConversation = null;
        // Máy chủ trả id xong chỉ chuyển khung chat khi người dùng vẫn đang ở khung conversation mới
        // (hoặc chưa chọn gì). Nếu họ đã mở conversation khác trong lúc chờ thì không kéo họ đi.
        final stillOnNewView =
            _isNewConversationMode || _selectedSessionId == null;
        if (stillOnNewView) _isNewConversationMode = false;
        if (result.conversationId.isNotEmpty &&
            result.source.isNotEmpty &&
            !isContinuingLocalOnPeer) {
          _sourceByConversation[result.conversationId] = result.source;
        }
        if (result.conversationId.isNotEmpty) {
          if (stillOnNewView) _selectedSessionId = result.conversationId;
          // Ghi nhớ model đã dùng cho conversation này để lần sau mở lại vẫn giữ nguyên
          _modelBySession[result.conversationId] = effectiveModel;
          if (optKey != result.conversationId &&
              _activeStreams.containsKey(optKey)) {
            final old = _activeStreams[optKey];
            final nextStreams = Map<String, ChatTurnStreamState>.from(
              _activeStreams,
            );
            nextStreams.remove(optKey);
            if (old != null &&
                !nextStreams.containsKey(result.conversationId)) {
              nextStreams[result.conversationId] = old.copyWith(
                conversationId: result.conversationId,
              );
            }
            _activeStreams = nextStreams;
          }
        }
      });
      _sessionsRepo.requestSync();
      if (isContinuingLocalOnPeer) {
        unawaited(_refreshRetryState(conversationId: targetConvId));
      }
    } else {
      setState(() {
        _pendingNewConversation = null;
        final currentOpt = _activeStreams[optKey] ?? optState;
        _activeStreams = {
          ..._activeStreams,
          optKey: currentOpt.copyWith(
            isRunning: false,
            activeStepType: 'error',
            error: result.error,
          ),
        };
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Không thể gửi tin nhắn tới Agent: ${result.error}'),
          backgroundColor: context.scheme.error,
        ),
      );
    }
  }

  /// Khóa tin đang gửi của khung chat hiện tại
  String get _outgoingKeyForView => _isNewConversationMode
      ? 'pending_optimistic'
      : (_selectedSessionId ?? 'pending_optimistic');

  void _addOutgoing(OutgoingMessage message) {
    final list = _outgoing[message.targetKey] ?? const <OutgoingMessage>[];
    _outgoing = {
      ..._outgoing,
      message.targetKey: [...list, message],
    };
  }

  /// Cập nhật tin đang gửi theo kết quả máy chủ. Thành công thì chuyển sang khóa conversation thật.
  void _settleOutgoing(OutgoingMessage sent, ChatSendResult result) {
    if (!mounted) return;
    setState(() {
      final fromKey = sent.targetKey;
      final list = _outgoing[fromKey];
      if (list == null) return;
      final toKey = result.ok && result.conversationId.isNotEmpty
          ? result.conversationId
          : fromKey;
      final next = <OutgoingMessage>[];
      for (final m in list) {
        if (m.id != sent.id) {
          next.add(m);
          continue;
        }
        next.add(
          result.ok
              ? m.copyWith(
                  status: OutgoingStatus.sent,
                  error: '',
                  targetKey: toKey,
                  conversationId: result.conversationId,
                  delivery: result.delivery,
                )
              : m.copyWith(status: OutgoingStatus.failed, error: result.error),
        );
      }
      final rest = Map<String, List<OutgoingMessage>>.from(_outgoing)
        ..remove(fromKey);
      if (toKey == fromKey) {
        rest[fromKey] = next;
      } else {
        rest[fromKey] = list.where((m) => m.id != sent.id).toList();
        if (rest[fromKey]!.isEmpty) rest.remove(fromKey);
        rest[toKey] = [
          ...(rest[toKey] ?? const []),
          ...next.where((m) => m.id == sent.id),
        ];
      }
      _outgoing = rest;
    });
  }

  /// Gửi lại tin lỗi với cùng mã: máy chủ nhận ra mã đã có thì không chạy lượt thứ hai
  Future<void> _retryOutgoing(OutgoingMessage failed) async {
    setState(() {
      final list = _outgoing[failed.targetKey] ?? const <OutgoingMessage>[];
      _outgoing = {
        ..._outgoing,
        failed.targetKey: [
          for (final m in list)
            m.id == failed.id
                ? m.copyWith(status: OutgoingStatus.sending, error: '')
                : m,
        ],
      };
    });
    final convId = failed.conversationId.isNotEmpty
        ? failed.conversationId
        : (failed.targetKey == 'pending_optimistic' ? '' : failed.targetKey);
    final result = await _dispatchPrompt(
      prompt: failed.text,
      projectPath: failed.projectPath,
      conversationId: convId,
      model: failed.model,
      images: failed.images,
      agentName: failed.agentName,
      clientMessageId: failed.id,
    );
    if (!mounted) return;
    _settleOutgoing(failed, result);
    if (result.ok) {
      // Conversation mới: chuyển khung chat sang conversation thật để tin vừa gửi vẫn hiện
      if (result.conversationId.isNotEmpty) {
        setState(() {
          _isNewConversationMode = false;
          _selectedSessionId ??= result.conversationId;
        });
      }
      _sessionsRepo.requestSync();
    }
  }

  /// Huỷ tin chưa gửi được (không gửi nữa)
  void _cancelOutgoing(OutgoingMessage failed) {
    setState(() {
      final list = _outgoing[failed.targetKey] ?? const <OutgoingMessage>[];
      final next = list.where((m) => m.id != failed.id).toList();
      _outgoing = {..._outgoing, failed.targetKey: next};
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
        .where(
          (s) =>
              s.id != source.id &&
              !_peerSessionIds.contains(s.id) &&
              sameProject(s),
        )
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
    if (isPeerModel(_sendModel)) {
      return (ok: false, message: 'Chưa hỗ trợ hẹn giờ cho model máy phụ');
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
        model: _sendModel,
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
    // Lỗi, hoặc server không trả lịch: đối soát lại để hiện đúng trạng thái thật
    if (!result.ok || result.pending == null) {
      await _refreshRetryState(conversationId: cid);
    }
    return (ok: result.ok, message: result.message);
  }

  /// Bỏ qua quyết định chờ xác nhận của conversation đang mở
  Future<void> _dismissRetryDecision() async {
    final cid = _selectedSessionId;
    if (cid == null || cid.isEmpty) return;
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
  }

  /// Hủy một tin đã hẹn giờ. Trả về false nếu đã gửi hoặc đã hủy.
  Future<bool> _cancelSchedule(String id) async {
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
    if (!ok) {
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
    final result = await _interactionsRepo.sendRetryNow(
      address: _serverAddress,
      conversationId: conversationId,
    );
    if (mounted) {
      _retryEpoch++;
      // Đến lượt gửi: máy chủ báo trạng thái "đang gửi lại" qua đối soát
      await _refreshRetryState(conversationId: conversationId);
    }
    return result;
  }

  Future<void> _cancelRetry(String conversationId) async {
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
  /// (thẻ tự biến mất); danh sách conversation được đồng bộ lại sau đó.
  Future<String?> _handleAnswerPermission(String requestId, bool allow) async {
    final cid = _selectedSessionId ?? '';
    if (cid.isEmpty) return 'Chưa chọn cuộc hội thoại';
    final error = await _chatRepo.answerRemotePermission(
      address: _serverAddress,
      conversationId: cid,
      requestId: requestId,
      allow: allow,
    );
    _sessionsRepo.requestSync();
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
    _sessionsRepo.requestSync();
    return error;
  }

  Future<void> _handleStopTurn() async {
    final cid = _selectedSessionId ?? '';
    if (cid.isEmpty) return;
    if (_peerSessionIds.contains(cid)) {
      // Conversation của máy phụ: dừng qua cầu nối
      await _bridgeRepo.stopTurn(_serverAddress, conversationId: cid);
      return;
    }
    await _chatRepo.stopRemoteChatTurn(
      address: _serverAddress,
      conversationId: cid,
    );
    _sessionsRepo.requestSync();
  }

  Future<void> _handleApprovePlan(PlanArtifactInfo plan) async {
    final active = _activeSession;
    if (active == null) return;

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
      await _loadFullSessionDetail(active.id);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Không thể duyệt kế hoạch: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _handleRejectPlan(PlanArtifactInfo plan, String feedback) async {
    final active = _activeSession;
    if (active == null) return;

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
      await _loadFullSessionDetail(active.id);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Gửi phản hồi thất bại: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _handleCancelPlan(PlanArtifactInfo plan) async {
    final active = _activeSession;
    if (active == null) return;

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
      await _loadFullSessionDetail(active.id);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('❌ Không thể hủy kế hoạch: ${res.message}'),
          backgroundColor: context.scheme.error,
          duration: const Duration(seconds: 4),
        ),
      );
    }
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

  Future<List<CustomAgentSpec>?> _handleFetchClaudeExtensions(
    String projectPath,
  ) {
    return _projectsRepo.fetchClaudeExtensions(
      address: _serverAddress,
      projectPath: projectPath,
    );
  }

  Future<List<CustomAgentSpec>?> _handleFetchMcpTools() {
    return _projectsRepo.fetchMcpTools(address: _serverAddress);
  }

  Future<bool?> _handleLoadOlderHistory() async {
    final active = _activeSession;
    // Đợi nạp xong chi tiết ban đầu thay vì gửi beforeStep=null và khóa nhầm phân trang
    if (active == null || active.steps.isEmpty) return true;

    // Bước cũ nhất theo THỜI GIAN. Không dùng stepIndex nhỏ nhất: bước của các thành viên trong chuỗi
    // nằm trong các transcript khác nhau nên chỉ số không so sánh được (agy thường có bước 0 ở thành viên
    // mới, khiến việc tải thêm dừng ngay). Server dùng mốc này cho chuỗi, còn conversation thường vẫn dùng
    // stepIndex nhỏ nhất.
    var earliest = active.steps.first;
    var earliestStep = earliest.stepIndex;
    for (final s in active.steps) {
      if (s.createdAt.isBefore(earliest.createdAt)) earliest = s;
      if (s.stepIndex < earliestStep) earliestStep = s.stepIndex;
    }

    final page = await _sessionsRepo.fetchSessionStepsPage(
      address: _serverAddress,
      sessionId: active.id,
      beforeStepIndex: earliestStep,
      beforeAt: earliest.createdAt,
      limit: 50,
    );

    if (!mounted) return null;
    if (page == null) return null;

    var addedSteps = false;
    if (page.steps.isNotEmpty) {
      setState(() {
        final idx = _sessions.indexWhere((s) => s.id == active.id);
        if (idx >= 0) {
          final current = _sessions[idx];
          final merged = prependOlderSteps(current.steps, page.steps);
          if (merged.length > current.steps.length) {
            addedSteps = true;
            _sessions[idx] = current.copyWith(steps: merged);
          }
        }
      });
    }
    return page.hasMore && addedSteps;
  }

  void _openAgentMapScreen() {
    // Đọc session qua hàm để màn hình tự cập nhật khi snapshot đổi (subagent mới, trạng thái mới)
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AgentMapScreen(sessionReader: () => _activeSession),
      ),
    );
  }

  /// Sơ đồ của một lượt trả lời: chỉ các sub-agent được gọi trong khoảng [span] của lượt.
  /// Đọc lại session mỗi lần vẽ nên lượt hiện tại vẫn cập nhật khi sub-agent chạy.
  void _openTurnAgentMap(TurnSpan span) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AgentMapScreen(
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

  List<FileTouchRecord> _mergeFilesTouched(
    List<FileTouchRecord> oldFiles,
    List<FileTouchRecord> newFiles,
  ) {
    if (newFiles.isEmpty) return oldFiles;
    if (oldFiles.isEmpty) return newFiles;

    final seen = <String>{};
    final merged = <FileTouchRecord>[];

    // Ưu tiên các records từ newFiles
    for (final f in newFiles) {
      final key = '${f.path}__${f.stepIndex}__${f.action}';
      if (seen.add(key)) {
        merged.add(f);
      }
    }

    // Bổ sung các records cũ từ oldFiles nếu chưa có
    for (final f in oldFiles) {
      final key = '${f.path}__${f.stepIndex}__${f.action}';
      if (seen.add(key)) {
        merged.add(f);
      }
    }

    return merged;
  }

  void _startNewConversationInProject(ProjectWorkspace? project) {
    _closeNonSplitPanelPages();
    setState(() {
      _isNewConversationMode = true;
      _selectedSessionId = null;
      if (project != null) {
        _activeChatProject = project;
      }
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

  /// Tải file từ khung chat qua luồng SFTP chung, có thanh % tiến trình
  Future<void> _downloadFileDirectly(String remotePath) async {
    final filename = remotePath.split('/').last;
    final res = await runWithDownloadProgress(
      context,
      name: filename,
      run: (onProgress) => _serverFilesRepo.downloadFileFromServer(
        address: _serverAddress,
        remotePath: remotePath,
        onProgress: onProgress,
      ),
    );

    if (!mounted) return;
    if (res.ok) {
      setState(() {
        _lastDownloadedFilePath = res.savedPath;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Đã tải xong: ${res.savedPath}'),
          duration: const Duration(seconds: 5),
          action: SnackBarAction(
            label: 'Mở tệp',
            onPressed: () {
              _serverFilesRepo.openDownloadedFile(res.savedPath);
            },
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Không thể tải file: ${res.error}'),
          backgroundColor: context.scheme.error,
        ),
      );
    }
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

  /// Mở màn Cài đặt (thư mục project, máy chủ, cầu nối, tài khoản)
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
    if (_sessions.isEmpty) return null;
    return _sessions.firstWhere(
      (s) => s.id == _selectedSessionId,
      orElse: () => _sessions.first,
    );
  }

  ChatTurnStreamState? get _currentSessionStream {
    if (_isNewConversationMode) {
      return _activeStreams['pending_optimistic'];
    }
    final cid = _selectedSessionId;
    if (cid == null) return _activeStreams['pending_optimistic'];
    return _activeStreams[cid] ?? _activeStreams['pending_optimistic'];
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
  ({String scope, String model}) get _quotaTarget => resolveQuotaTarget(
    selectedModel: _effectiveModel,
  );

  String get _quotaScope => _quotaTarget.scope;

  /// Lấy quota đúng theo model đang chọn ở chatbox: Claude → `/api/quota/claude`,
  /// agy → `/api/quota/agy`, Codex → `/api/quota/codex`, máy bridge (`peer:*`) → `/api/bridge/quota?provider=*`.
  /// Không kết nối được thì báo "không có dữ liệu", không giữ số cũ.
  Future<void> _refreshQuota() async {
    final scope = _quotaScope;
    final seq = ++_quotaRequestSeq;
    final address = _serverAddress;
    if (isPeerQuotaScope(scope)) {
      final provider = quotaProviderOf(scope);
      if (mounted) {
        setState(
          () => _quotaReports.putIfAbsent(
            scope,
            () => QuotaReport.loading(provider),
          ),
        );
      }
      final report = await _bridgeRepo.fetchPeerQuota(
        address,
        provider: provider,
      );
      if (!mounted || seq != _quotaRequestSeq) return;
      setState(() {
        _quotaReports[scope] =
            report ??
            QuotaReport.missing(provider, 'Không kết nối được máy phụ');
      });
      return;
    }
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
      setState(() {
        _activeStreams = Map<String, ChatTurnStreamState>.from(_activeStreams)
          ..removeWhere((_, s) => !s.isRunning && s.needsVerification);
      });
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
    final projectName =
        _activeChatProject?.name ?? session?.projectName ?? '';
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
          DateTime.now().difference(last) < const Duration(milliseconds: 1500)) {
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
    unawaited(_refreshActiveGitStatus(force: projectRoot != _activeGitStatusPath));
  }

  /// Quay về màn hình chính: đóng mọi trang panel đang mở.
  void _closePanelPages() {
    if (_panelPages.isEmpty) return;
    setState(_completeAndClearPanels);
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

    return ResizableSplitView(
      showLeft: leftPane != null,
      minLeftWidth: panelSplit ? 300 : 280,
      minRightWidth: panelSplit ? 360 : 420,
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
        child: child,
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
          title: s.title,
          projectName: s.projectName,
          icon: Icons.chat_bubble_outline_rounded,
          color: context.scheme.onSurfaceVariant,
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
              content: _buildDesktopContent(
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

  /// Chọn một conversation từ rail (giống thao tác trong sidebar)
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
    _refreshActiveInteractions();
    // Join room của conversation vừa chọn ngay, không chờ sessions:list (nếu không, stream và trạng thái chạy không tới UI)
    _setupFileChangesListener();
    if (session.steps.isEmpty) {
      _loadFullSessionDetail(session.id);
    }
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
          case 'sftp':
            _openServerFileBrowser(initialTab: 0);
            break;
          case 'git':
            _openActiveGitHistory();
            break;
          case 'theme':
            widget.onToggleTheme();
            break;
          case 'palette':
            _showThemeColorPicker(context);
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
          value: 'sftp',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.folder_special_outlined, size: 19),
            title: Text('Duyệt SFTP Server'),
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
        PopupMenuItem(
          value: 'palette',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.palette_outlined,
              size: 19,
              color: colorScheme.primary,
            ),
            title: const Text('Giao diện & Hình nền'),
          ),
        ),
        const PopupMenuItem(
          value: 'settings',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.settings_outlined, size: 19),
            title: Text('Cài đặt Server'),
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
            tooltip: 'Duyệt SFTP & Tải File từ Rust Server',
            visualDensity: VisualDensity.compact,
            onPressed: () => _openServerFileBrowser(initialTab: 0),
            icon: const Icon(Icons.folder_special_outlined, size: 18),
          ),
          IconButton(
            tooltip: 'Xem Git Tree & Lịch sử Commit',
            visualDensity: VisualDensity.compact,
            onPressed: _openActiveGitHistory,
            icon: const Icon(Icons.account_tree_outlined, size: 18),
          ),
          IconButton(
            tooltip: 'Giao diện & Hình nền',
            visualDensity: VisualDensity.compact,
            onPressed: () => _showThemeColorPicker(context),
            icon: Icon(
              Icons.palette_outlined,
              size: 18,
              color: context.scheme.primary,
            ),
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

    Widget glassIconBtn({
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
      Color? iconColor,
    }) {
      return Tooltip(
        message: tooltip,
        child: LiquidGlassPill(
          cornerRadius: 21,
          shadowBlur: 10,
          child: InkWell(
            borderRadius: BorderRadius.circular(21),
            onTap: onTap,
            child: SizedBox(
              width: 42,
              height: 42,
              child: Icon(
                icon,
                size: 20,
                color: iconColor ?? colorScheme.onSurface,
              ),
            ),
          ),
        ),
      );
    }

    final centerPill = LiquidGlassPill(
      cornerRadius: 23,
      shadowBlur: 10,
      child: InkWell(
        borderRadius: BorderRadius.circular(23),
        onTap: _openSettings,
        child: SizedBox(
          width: double.infinity,
          height: 44,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Image.asset(
                    'assets/images/logo.png',
                    width: 28,
                    height: 28,
                    fit: BoxFit.cover,
                  ),
                ),
                const SizedBox(width: 9),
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
        isMobile ? 10 : 16,
        topInset + (isMobile ? 6 : 10),
        isMobile ? 10 : 16,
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
    return ChatCanvasView(
      outgoingMessages: _outgoing[_outgoingKeyForView] ?? const [],
      onRetryOutgoing: _retryOutgoing,
      onCancelOutgoing: _cancelOutgoing,
      floatingTopHeader: floatingHeader,
      desktopLeftInset: desktopLeftInset,
      workspaceRoot: _serverWorkspaceRoot,
      session: activeSession,
      projects: _projects,
      selectedProject: _activeChatProject,
      availableAgents: _availableAgents,
      availableModels: _availableModels,
      modelLabels: _modelLabels,
      blockedReason:
          peerBlockReason(
            model: _sendModel,
            connected: _peerConnected,
            host: _peerHost,
          ) ??
          mountBlockReason(_activeChatProject),
      peerHost: _peerHost,
      isPeerSession: _peerSessionIds.contains(activeSession?.id ?? ''),
      effortLevels: _effortLevels,
      modelContextLimits: {..._modelContextLimits, ..._peerContextLimits},
      quotaScope: _quotaScope,
      quotaModel: _quotaTarget.model,
      quotaReports: Map.of(_quotaReports),
      selectedAgent: _selectedAgent,
      selectedModel: _selectedModel,
      isNewConversationMode: _isNewConversationMode,
      isSending: _isSendingPrompt,
      activeStream: _currentSessionStream,
      lastDownloadedFilePath: _lastDownloadedFilePath,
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
      isDetailLoading:
          _selectedSessionId != null &&
          _detailLoadingIds.contains(_selectedSessionId),
      detailFailed:
          _selectedSessionId != null &&
          _detailFailedIds.contains(_selectedSessionId),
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
      onOpenDownloadedFile: (path) => _serverFilesRepo.openDownloadedFile(path),
      onApprovePlan: _handleApprovePlan,
      onRejectPlan: _handleRejectPlan,
      onCancelPlan: _handleCancelPlan,
      onLoadOlderHistory: _handleLoadOlderHistory,
      onFetchClaudeExtensions: _handleFetchClaudeExtensions,
      onFetchMcpTools: _handleFetchMcpTools,
      onOpenTurnAgentMap: _openTurnAgentMap,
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
  void _showThemeColorPicker(BuildContext context) {
    showChatThemePickerSheet(context);
  }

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

        // Tiêu đề phân mục Workspaces & Nút Tạo Project nhanh
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 10, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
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
              ),
              const SizedBox(width: 6),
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
        ),

        // 3. Danh sách Workspaces / Projects và các cuộc hội thoại
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            itemCount: projectNames.length,
            itemBuilder: (context, index) {
              final projName = projectNames[index];
              final projSessions = groupedByProject[projName] ?? const [];
              final projWorkspace = _projects.firstWhere(
                (p) => p.name == projName,
                orElse: () => ProjectWorkspace(
                  id: projName,
                  name: projName,
                  // Đường dẫn thật của conversation trong nhóm (nhóm máy phụ không có đường dẫn đoán được)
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
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                ),
                onPressed: () {
                  if (Navigator.of(context).canPop() && isMobileDrawer) {
                    Navigator.of(context).pop();
                  }
                  _openFromSidebar(context, const TrashScreen());
                },
                icon: Icon(Icons.delete_sweep_rounded, size: 16, color: colorScheme.primary),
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
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                ),
                onPressed: () {
                  if (Navigator.of(context).canPop() && isMobileDrawer) {
                    Navigator.of(context).pop();
                  }
                  _openFromSidebar(context, const ApiDocsScreen());
                },
                icon: Icon(Icons.api_rounded, size: 16, color: colorScheme.primary),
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
        initiallyExpanded: projectSessions.isNotEmpty || hasSelected,
        tilePadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
        childrenPadding: const EdgeInsets.only(left: 10, right: 4, bottom: 4),
        visualDensity: VisualDensity.compact,
        leading: Icon(
          project.isMount ? Icons.cloud_outlined : Icons.folder_outlined,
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
                          Text(
                            'Đang tải conversation…',
                            style: textTheme.labelSmall?.copyWith(
                              color: colorScheme.onSurfaceVariant.withAlpha(
                                150,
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
              final int totalSessions = projectSessions.length;
              final bool hasOverflow = totalSessions > 5;
              final bool isExpanded =
                  _expandedProjects.contains(project.name) ||
                  _searchQuery.isNotEmpty;
              final visibleSessions = (isExpanded || !hasOverflow)
                  ? projectSessions
                  : projectSessions.take(5).toList();
              final int remainingCount = totalSessions - 5;

              return Column(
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
                  if (hasOverflow && _searchQuery.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(
                        top: 2,
                        bottom: 4,
                        left: 4,
                        right: 4,
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          setState(() {
                            if (isExpanded) {
                              _expandedProjects.remove(project.name);
                            } else {
                              _expandedProjects.add(project.name);
                            }
                          });
                        },
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: colorScheme.surfaceContainerHighest
                                .withAlpha(90),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: colorScheme.outlineVariant.withAlpha(60),
                              width: 0.8,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                isExpanded
                                    ? Icons.keyboard_arrow_up_rounded
                                    : Icons.keyboard_arrow_down_rounded,
                                size: 14,
                                color: colorScheme.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                isExpanded
                                    ? 'Thu gọn danh sách'
                                    : 'Xem thêm ($remainingCount cuộc hội thoại khác)',
                                style: textTheme.labelSmall?.copyWith(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: colorScheme.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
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
    final isRunning =
        !session.isInterrupted &&
        (session.status == AgentStatus.running ||
            _activeStreams[session.id]?.isRunning == true);

    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () {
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
          _refreshActiveInteractions();
          // Join room của conversation vừa chọn ngay (không chờ sessions:list)
          _setupFileChangesListener();
          if (session.steps.isEmpty) {
            _loadFullSessionDetail(session.id);
          }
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
              ] else if (_peerSessionIds.contains(session.id)) ...[
                // Conversation máy phụ: icon đám mây, không phân biệt màu theo Claude hay agy
                Icon(
                  Icons.cloud_rounded,
                  size: 13,
                  color: isSelected
                      ? colorScheme.tertiary
                      : colorScheme.tertiary.withAlpha(180),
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
