import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'package:muop_agent/core/network/json_utils.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/bridge/domain/bridge_repository.dart';
import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/sessions/domain/step_merge.dart';

/// Hàm tải chi tiết conversation máy phụ qua `GET /api/bridge/session?id=...`.
typedef BridgePeerSessionFetcher = Future<Map<String, dynamic>?> Function({
  required String address,
  required String id,
});

/// Hàm tải một trang đồng bộ từ `GET /api/conversation/sync?syncId=...&pageToken=...`.
typedef ConversationSyncPageFetcher = Future<ConversationSyncPage?> Function({
  required String address,
  required String syncId,
  String? pageToken,
});

/// Hàm tải một trang lịch sử cũ hơn từ `GET /api/session/steps`.
typedef ConversationOlderStepsFetcher =
    Future<SessionStepsPageResult?> Function({
      required String address,
      required String sessionId,
      int? beforeStepIndex,
      DateTime? beforeAt,
      int limit,
    });

/// Giai đoạn đồng bộ của một ChatView.
enum ConversationSyncPhase {
  /// Chat mới chưa có ID: không đăng ký room nào.
  blank,

  /// Đang mở hội thoại lần đầu (watch + tải trang cuối + đối soát head).
  loading,

  /// Đang đồng bộ bù sau reconnect / app resume / phát hiện thiếu phiên bản.
  resyncing,

  /// Đã vào đúng room, theo kịp mốc head của server và socket đang live.
  synced,

  /// Mất kết nối socket khi đang xem một hội thoại (giữ nội dung đã có nhưng khóa thao tác).
  disconnected,

  /// Đồng bộ thất bại hoặc quá giờ (tắt spinner, hiện nguyên nhân + cho bấm Thử lại).
  error,

  /// Hội thoại đã bị xóa hoặc mất quyền truy cập (đóng đăng ký, hiện thông báo).
  closed,
}

/// Ảnh chụp bất biến của trạng thái đồng bộ ChatView.
/// Dùng làm nguồn sự thật duy nhất để render nội dung và quyết định khóa ô nhập / hành động.
class ConversationSyncState {
  const ConversationSyncState({
    required this.phase,
    required this.isSocketLive,
    this.requestedConversationId,
    this.rootId,
    this.viewId,
    this.cursor,
    this.session,
    this.steps = const [],
    this.activeStream,
    this.hasSyncedOnce = false,
    this.isLoadingOlderSteps = false,
    this.hasMoreOlderSteps = false,
    this.olderStepsError,
    this.errorMessage,
    this.resetReason,
    this.renderVersion = 0,
    this.selectionSeq = 0,
    this.messageFlowEventSeq = 0,
  });

  final ConversationSyncPhase phase;
  final bool isSocketLive;

  /// ID hội thoại Dashboard yêu cầu mở (có thể là alias/con trước khi server chuẩn hóa về [rootId]).
  final String? requestedConversationId;

  /// ID hội thoại gốc đã được server xác nhận qua ACK `conversation:watch`.
  final String? rootId;

  /// Mã phiên đăng ký room riêng cho lần mở này (tránh lệnh unwatch cũ hủy đăng ký mới).
  final String? viewId;

  /// Mốc đồng bộ liên tục cuối cùng đã áp dụng đầy đủ. Chỉ tiến khi nhận đủ dữ liệu.
  final String? cursor;

  /// Metadata + danh sách [steps] hiện tại của hội thoại đang xem.
  final ConversationSession? session;

  /// Danh sách bước bất biến hiện tại (khớp với `session?.steps` khi có [session]).
  final List<AgentStep> steps;

  /// Trạng thái stream đang chạy / vừa kết thúc của đúng room đang xem.
  final ChatTurnStreamState? activeStream;

  /// `true` sau khi đã đồng bộ trọn vẹn ít nhất một lần cho lựa chọn hiện tại.
  final bool hasSyncedOnce;

  /// Đang tải thêm trang lịch sử cũ (khóa thao tác chat, vẫn cho cuộn/đọc/chuyển chat).
  final bool isLoadingOlderSteps;

  /// Còn trang lịch sử cũ hơn có thể tải khi cuộn lên.
  final bool hasMoreOlderSteps;

  /// Lỗi của lần tải lịch sử cũ gần nhất (không khóa chat nếu phần mới nhất vẫn synced).
  final String? olderStepsError;

  /// Nguyên nhân lỗi / đóng đăng ký bằng tiếng Việt để hiển thị trên UI.
  final String? errorMessage;

  /// Lý do nếu server yêu cầu nạp lại trang cuối (`resetRequired`).
  final String? resetReason;

  /// Tăng đơn điệu mỗi khi dữ liệu render (`steps`, `session`, `activeStream`) thay đổi.
  final int renderVersion;

  /// Số thứ tự của lựa chọn hiện tại (tăng mỗi lần đổi hội thoại hoặc mở chat mới, kể cả A → B → A).
  final int selectionSeq;

  /// Tăng đơn điệu mỗi khi nhận bất kỳ event nào cập nhật luồng tin mới (`conversation:update` /
  /// `conversation:stream` hoặc bản bridge). Không tăng khi tải trang lịch sử cũ.
  final int messageFlowEventSeq;

  /// Đang theo dõi một hội thoại có ID (không phải chat trắng và chưa đóng vĩnh viễn).
  bool get isWatching =>
      phase != ConversationSyncPhase.blank &&
      phase != ConversationSyncPhase.closed &&
      requestedConversationId != null;

  /// Đang có tác vụ tải/đồng bộ chạy (dùng để hiện spinner). Lỗi/timeout luôn tắt spinner.
  bool get isBusy =>
      phase == ConversationSyncPhase.loading ||
      phase == ConversationSyncPhase.resyncing ||
      isLoadingOlderSteps;

  /// Có thể hiện nút "Thử lại" đồng bộ.
  bool get canRetry =>
      phase == ConversationSyncPhase.error &&
      isSocketLive &&
      requestedConversationId != null;

  /// Điều kiện mở khóa ô nhập và mọi hành động trong chat (dùng chung cho widget lẫn hàm thực thi).
  ///
  /// - Chat mới (blank): mở khi socket ứng dụng đang live.
  /// - Chat có ID: chỉ mở khi socket live, đã vào đúng room (`rootId`), ở trạng thái `synced`
  ///   (đã chốt head và không có khoảng thiếu) và không đang tải lịch sử cũ.
  bool get canInteract {
    if (phase == ConversationSyncPhase.blank) {
      return isSocketLive;
    }
    return isSocketLive &&
        phase == ConversationSyncPhase.synced &&
        !isLoadingOlderSteps &&
        rootId != null &&
        rootId!.isNotEmpty;
  }

  bool get isLocked => !canInteract;

  /// Nhãn tiếng Việt hiển thị tại `composer-blocked`; `null` khi được phép thao tác.
  String? get blockedReason {
    if (canInteract) return null;
    if (!isSocketLive || phase == ConversationSyncPhase.disconnected) {
      return 'Mất kết nối';
    }
    switch (phase) {
      case ConversationSyncPhase.blank:
        return null;
      case ConversationSyncPhase.loading:
        return 'Đang tải hội thoại…';
      case ConversationSyncPhase.resyncing:
        return 'Đang đồng bộ tin mới…';
      case ConversationSyncPhase.synced:
        if (isLoadingOlderSteps) return 'Đang tải lịch sử hội thoại…';
        return 'Đang đồng bộ tin mới…';
      case ConversationSyncPhase.disconnected:
        return 'Mất kết nối';
      case ConversationSyncPhase.error:
        return (errorMessage != null && errorMessage!.isNotEmpty)
            ? errorMessage
            : 'Không đồng bộ được hội thoại';
      case ConversationSyncPhase.closed:
        return (errorMessage != null && errorMessage!.isNotEmpty)
            ? errorMessage
            : 'Hội thoại không còn tồn tại hoặc không có quyền truy cập';
    }
  }
}

/// Một nơi duy nhất quản lý đăng ký room, đồng bộ bù và trạng thái khóa cho ChatView.
///
/// - Gắn listener `conversation:update` và `conversation:stream` trước khi `conversation:watch`.
/// - Tạm giữ event đến trong lúc chờ ACK / tải phân trang `GET /api/conversation/sync` / chốt `conversation:head`.
/// - Chỉ tiến [ConversationSyncState.cursor] khi đã áp dụng trọn vẹn phần dữ liệu tương ứng.
/// - Mọi yêu cầu đổi hội thoại (kể cả A → B → A), mở chat mới, đổi server, disconnect hoặc dispose
///   đều tăng số thứ tự thế hệ để vô hiệu hóa phản hồi cũ và hủy bộ gộp stream đang chờ.
class ConversationSyncController extends ChangeNotifier {
  ConversationSyncController({
    required SocketTransport gateway,
    required this._serverAddress,
    SessionRepository? sessionRepository,
    ConversationSyncPageFetcher? fetchSyncPage,
    ConversationOlderStepsFetcher? fetchOlderStepsPage,
    this._ackTimeout = const Duration(seconds: 10),
    this._streamFlushInterval = const Duration(milliseconds: 100),
    this._maxBufferedUpdates = 128,
    this._maxSyncRecoveryAttempts = 3,
    this._startingWatchRetryDelay = const Duration(milliseconds: 500),
    this._maxStartingWatchRetries = 40,
    this._viewIdGenerator,
    bool? initialSocketLive,
  }) : assert(
         sessionRepository != null || fetchSyncPage != null,
         'Cần truyền sessionRepository hoặc fetchSyncPage',
       ),
       _gateway = gateway,
       _fetchSyncPage =
           fetchSyncPage ?? sessionRepository!.fetchConversationSyncPage,
       _fetchOlderStepsPage =
           fetchOlderStepsPage ?? sessionRepository?.fetchSessionStepsPage {
    _isSocketLive = initialSocketLive ?? gateway.connected;
    _state = ConversationSyncState(
      phase: ConversationSyncPhase.blank,
      isSocketLive: _isSocketLive,
    );

    // Gắn listener trước mọi lệnh conversation:watch để không bỏ lỡ event sau khi server join room.
    _updateSub = _gateway.on('conversation:update').listen(_onUpdateRaw);
    _streamSub = _gateway.on('conversation:stream').listen(_onStreamRaw);
    _statusSub = _gateway.statusStream.listen(setSocketLive);
    _connectSub = _gateway.connectEvents.listen((_) => _onSocketConnectEvent());
  }

  static const int _maxTrackedCursors = 256;
  static const int _maxTrackedTurns = 32;

  final SocketTransport _gateway;
  String _serverAddress;
  final ConversationSyncPageFetcher _fetchSyncPage;
  final ConversationOlderStepsFetcher? _fetchOlderStepsPage;
  final Duration _ackTimeout;
  final Duration _streamFlushInterval;
  final int _maxBufferedUpdates;
  final int _maxSyncRecoveryAttempts;
  final Duration _startingWatchRetryDelay;
  final int _maxStartingWatchRetries;
  final String Function()? _viewIdGenerator;

  late final StreamSubscription<dynamic> _updateSub;
  late final StreamSubscription<dynamic> _streamSub;
  late final StreamSubscription<bool> _statusSub;
  late final StreamSubscription<void> _connectSub;

  final StreamController<ConversationSyncState> _stateController =
      StreamController<ConversationSyncState>.broadcast();

  bool _disposed = false;
  bool _isSocketLive = false;
  bool _needsResyncOnConnect = false;
  bool _syncInFlight = false;
  bool _isBuffering = false;
  bool _bufferOverflowed = false;

  int _selectionSeq = 0;
  int _syncAttemptSeq = 0;
  int _viewIdCounter = 0;
  int _renderVersion = 0;
  int _messageFlowEventSeq = 0;

  ConversationSyncPhase _phase = ConversationSyncPhase.blank;
  String? _requestedConversationId;
  String? _rootId;
  String? _viewId;
  String? _cursor;
  ConversationSession? _session;
  List<AgentStep> _steps = const [];
  ChatTurnStreamState? _activeStream;
  bool _hasSyncedOnce = false;
  bool _isLoadingOlderSteps = false;
  bool _hasMoreOlderSteps = false;
  String? _olderStepsError;
  String? _errorMessage;
  String? _resetReason;

  final List<ConversationUpdateEvent> _bufferedUpdates = [];
  final List<ConversationStreamEvent> _bufferedStreams = [];
  final Set<String> _tombstoneStepIds = {};
  final Queue<String> _appliedCursorOrder = Queue<String>();
  final Set<String> _appliedCursors = {};

  final Map<String, int> _lastStreamSeqByTurn = {};
  final Queue<String> _turnSeqOrder = Queue<String>();
  final Set<String> _endedTurnIds = {};
  final Queue<String> _endedTurnOrder = Queue<String>();
  ConversationStreamEvent? _pendingStreamEvent;
  Timer? _streamFlushTimer;

  late ConversationSyncState _state;

  /// Ảnh chụp trạng thái hiện tại.
  ConversationSyncState get state => _state;

  /// Luồng ảnh chụp trạng thái mỗi khi có thay đổi (song song với [ChangeNotifier]).
  Stream<ConversationSyncState> get stateStream => _stateController.stream;

  String get serverAddress => _serverAddress;
  ConversationSyncPhase get phase => _state.phase;
  ConversationSession? get session => _state.session;
  List<AgentStep> get steps => _state.steps;
  ChatTurnStreamState? get activeStream => _state.activeStream;
  String? get rootId => _state.rootId;
  String? get cursor => _state.cursor;
  bool get canInteract => _state.canInteract;
  bool get isLocked => _state.isLocked;
  bool get isBusy => _state.isBusy;
  bool get canRetry => _state.canRetry;
  String? get blockedReason => _state.blockedReason;

  /// Mở và theo dõi một hội thoại có ID.
  ///
  /// - Tự rời room cũ bằng đúng `viewId` cũ trước khi đăng ký room mới.
  /// - Mọi phản hồi muộn của lựa chọn trước (kể cả khi chọn lại A trong A → B → A) đều bị bỏ qua.
  /// - Có thể truyền [seedSummary] từ sidebar để hiển thị tiêu đề trong lúc tải, nhưng vẫn giữ khóa chat.
  Future<void> openConversation(
    String conversationId, {
    ConversationSession? seedSummary,
    bool force = false,
  }) async {
    if (_disposed) return;
    final trimmed = conversationId.trim();
    if (trimmed.isEmpty) {
      enterNewConversation();
      return;
    }

    final sameSelection =
        !force &&
        _phase != ConversationSyncPhase.blank &&
        _phase != ConversationSyncPhase.error &&
        _phase != ConversationSyncPhase.closed &&
        (_requestedConversationId == trimmed || _rootId == trimmed);
    if (sameSelection) {
      if (seedSummary != null && _session == null) {
        _session = seedSummary.copyWith(steps: _steps);
        _bumpRenderVersion();
        _publishState();
      }
      return;
    }

    _unwatchActiveRoom();
    final seq = ++_selectionSeq;
    _syncAttemptSeq++;
    _resetSelectionState();

    _requestedConversationId = trimmed;
    _viewId = _nextViewId();
    _session = seedSummary?.copyWith(steps: const []);
    _phase = _isSocketLive
        ? ConversationSyncPhase.loading
        : ConversationSyncPhase.disconnected;
    _needsResyncOnConnect = !_isSocketLive;
    _bumpRenderVersion();
    _publishState();

    if (!_isSocketLive) return;
    await _runSyncLoop(seq: seq, attemptSeq: ++_syncAttemptSeq);
  }

  /// Chuyển sang chat mới (trắng): rời room cũ, hủy mọi đồng bộ đang chạy và không đăng ký room nào.
  void enterNewConversation() {
    if (_disposed) return;
    _unwatchActiveRoom();
    _selectionSeq++;
    _syncAttemptSeq++;
    _resetSelectionState();
    _phase = ConversationSyncPhase.blank;
    _needsResyncOnConnect = false;
    _bumpRenderVersion();
    _publishState();
  }

  /// Nhận trạng thái socket live từ Dashboard hoặc từ [SocketTransport.statusStream] (idempotent).
  void setSocketLive(bool live) {
    if (_disposed) return;
    if (live) {
      _handleSocketConnected();
    } else {
      _handleSocketDisconnected();
    }
  }

  /// Gọi khi ứng dụng quay lại từ nền: khóa ngay và đồng bộ bù từ mốc đã áp dụng.
  Future<void> onAppResume() async {
    if (_disposed) return;
    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) return;
    if (!_isSocketLive) {
      if (_phase != ConversationSyncPhase.disconnected) {
        _phase = ConversationSyncPhase.disconnected;
        _needsResyncOnConnect = true;
        _publishState();
      }
      return;
    }
    if (_syncInFlight) return;
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _errorMessage = null;
    _publishState();
    await _runSyncLoop(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq);
  }

  /// Thử lại đồng bộ sau khi gặp lỗi hoặc quá giờ.
  Future<void> retrySync() async {
    if (_disposed) return;
    if (_requestedConversationId == null ||
        _phase == ConversationSyncPhase.blank) {
      return;
    }
    if (!_isSocketLive) {
      _phase = ConversationSyncPhase.disconnected;
      _needsResyncOnConnect = true;
      _publishState();
      return;
    }
    _viewId ??= _nextViewId();
    _errorMessage = null;
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _publishState();
    await _runSyncLoop(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq);
  }

  /// Đối soát chủ động sau thao tác ghi (gửi, dừng, hủy lịch, duyệt plan...).
  /// Nếu server đã tiến mốc mới hơn mốc hiện tại thì tự khóa và đồng bộ bù đến head.
  Future<void> reconcile() async {
    if (_disposed) return;
    if (!_hasActiveSelection ||
        _phase == ConversationSyncPhase.closed ||
        !_isSocketLive) {
      return;
    }
    if (_syncInFlight) return;
    if (_phase != ConversationSyncPhase.synced || _rootId == null) {
      await retrySync();
      return;
    }

    final seq = _selectionSeq;
    final attemptSeq = _syncAttemptSeq;
    final head = await _requestHead(_rootId!);
    if (_disposed || seq != _selectionSeq || attemptSeq != _syncAttemptSeq) {
      return;
    }
    if (head == null || !head.ok) {
      if (head != null && _isClosedError(head.errorCode, head.error)) {
        _closeSubscription(head.error);
        return;
      }
      _phase = ConversationSyncPhase.resyncing;
      _publishState();
      await _runSyncLoop(seq: seq, attemptSeq: ++_syncAttemptSeq);
      return;
    }
    if (_needsCatchUpToHead(head.throughCursor)) {
      _phase = ConversationSyncPhase.resyncing;
      _publishState();
      await _runSyncLoop(seq: seq, attemptSeq: ++_syncAttemptSeq);
    }
  }

  /// Tải thêm một trang lịch sử cũ hơn (mặc định 50 bước) khi cuộn lên.
  ///
  /// - Khóa thao tác chat trong lúc tải (`isLoadingOlderSteps == true`).
  /// - Không để trang cũ về muộn ghi đè bước mới hơn hoặc khôi phục bước đã xóa.
  /// - Lỗi tải lịch sử cũ chỉ kết thúc lần tải đó và mở lại chat nếu phần mới nhất vẫn đồng bộ.
  Future<void> loadOlderSteps({int limit = 50}) async {
    if (_disposed) return;
    final fetcher = _fetchOlderStepsPage;
    if (fetcher == null) return;
    if (_phase != ConversationSyncPhase.synced ||
        _isLoadingOlderSteps ||
        !_hasMoreOlderSteps ||
        _steps.isEmpty ||
        _rootId == null ||
        _rootId!.isEmpty) {
      return;
    }

    final seq = _selectionSeq;
    final targetRootId = _rootId!;
    final earliest = _steps.first;

    _isLoadingOlderSteps = true;
    _olderStepsError = null;
    _publishState();

    SessionStepsPageResult? page;
    try {
      page = await fetcher(
        address: _serverAddress,
        sessionId: targetRootId,
        beforeStepIndex: earliest.stepIndex > 0 ? earliest.stepIndex : null,
        beforeAt: earliest.createdAt,
        limit: limit,
      );
    } catch (_) {
      page = null;
    }

    if (_disposed || seq != _selectionSeq) return;

    _isLoadingOlderSteps = false;
    if (page == null) {
      _olderStepsError = 'Không tải được lịch sử cũ';
      _publishState();
      return;
    }

    final merged = prependOlderSteps(
      _steps,
      page.steps,
      removedStepIds: _tombstoneStepIds,
    );
    final addedAny = merged.length > _steps.length;
    _steps = merged;
    _hasMoreOlderSteps = page.hasMore && addedAny;
    if (_session != null) {
      _session = _session!.copyWith(steps: _steps);
    }
    if (addedAny) {
      _bumpRenderVersion();
    }
    _publishState();
  }

  /// Phản ứng khi nhận sự kiện `session:removed` cho hội thoại đang xem.
  void handleSessionRemoved(String conversationId) {
    if (_disposed) return;
    if (_phase == ConversationSyncPhase.blank) return;
    if (conversationId == _rootId ||
        conversationId == _requestedConversationId) {
      _closeSubscription('Hội thoại đã bị xóa');
    }
  }

  /// Đổi địa chỉ server: rời room cũ, vô hiệu hóa mọi đồng bộ cũ và đưa về trạng thái trắng.
  void updateServerAddress(String address) {
    if (_disposed || _serverAddress == address) return;
    _serverAddress = address;
    enterNewConversation();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _unwatchActiveRoom();
    _disposed = true;
    _selectionSeq++;
    _syncAttemptSeq++;
    _cancelStreamTimer();
    unawaited(_updateSub.cancel());
    unawaited(_streamSub.cancel());
    unawaited(_statusSub.cancel());
    unawaited(_connectSub.cancel());
    unawaited(_stateController.close());
    super.dispose();
  }

  bool get _hasActiveSelection =>
      _phase != ConversationSyncPhase.blank &&
      _requestedConversationId != null &&
      _requestedConversationId!.isNotEmpty;

  String _nextViewId() {
    if (_viewIdGenerator != null) return _viewIdGenerator();
    return 'view-${++_viewIdCounter}';
  }

  void _resetSelectionState() {
    _cancelStreamTimer();
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _requestedConversationId = null;
    _rootId = null;
    _viewId = null;
    _cursor = null;
    _session = null;
    _steps = const [];
    _activeStream = null;
    _hasSyncedOnce = false;
    _isLoadingOlderSteps = false;
    _hasMoreOlderSteps = false;
    _olderStepsError = null;
    _errorMessage = null;
    _resetReason = null;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _tombstoneStepIds.clear();
    _appliedCursorOrder.clear();
    _appliedCursors.clear();
    _clearStreamTracking();
  }

  void _clearStreamTracking() {
    _cancelStreamTimer();
    _pendingStreamEvent = null;
    _lastStreamSeqByTurn.clear();
    _turnSeqOrder.clear();
    _endedTurnIds.clear();
    _endedTurnOrder.clear();
  }

  void _cancelStreamTimer() {
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
  }

  void _unwatchActiveRoom() {
    final prevViewId = _viewId;
    final prevConvId = _rootId ?? _requestedConversationId;
    if (prevViewId == null ||
        prevViewId.isEmpty ||
        prevConvId == null ||
        prevConvId.isEmpty) {
      return;
    }
    if (_isSocketLive) {
      _gateway.emit('conversation:unwatch', {
        'viewId': prevViewId,
        'conversationId': prevConvId,
      });
    }
  }

  void _handleSocketDisconnected() {
    final wasLive = _isSocketLive;
    _isSocketLive = false;
    _syncAttemptSeq++;
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _cancelStreamTimer();
    _pendingStreamEvent = null;

    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) {
      if (wasLive) _publishState();
      return;
    }

    _needsResyncOnConnect = true;
    // Giữ nguyên steps, session, cursor và vị trí đọc; chỉ khóa ngay bằng phase disconnected.
    _phase = ConversationSyncPhase.disconnected;
    _errorMessage = null;
    _publishState();
  }

  void _handleSocketConnected() {
    final wasLive = _isSocketLive;
    _isSocketLive = true;

    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) {
      if (!wasLive) _publishState();
      return;
    }

    final shouldSync =
        !wasLive ||
        _needsResyncOnConnect ||
        _phase == ConversationSyncPhase.disconnected ||
        _phase == ConversationSyncPhase.loading;
    if (!shouldSync || _syncInFlight) {
      if (!wasLive) _publishState();
      return;
    }

    _needsResyncOnConnect = false;
    // Cấp viewId mới trên kết nối socket mới để ACK cũ không khớp được.
    _viewId = _nextViewId();
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _errorMessage = null;
    _syncInFlight = true;
    _publishState();

    unawaited(_runSyncLoop(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq));
  }

  void _onSocketConnectEvent() {
    if (_disposed) return;
    if (!_isSocketLive) {
      _handleSocketConnected();
      return;
    }
    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) return;
    if (_syncInFlight) return;
    if (_needsResyncOnConnect || _phase == ConversationSyncPhase.disconnected) {
      _handleSocketConnected();
    }
  }

  /// Vòng đồng bộ đầy đủ: watch → tải mọi trang `/api/conversation/sync` → xả bộ đệm → chốt `conversation:head`.
  /// Tự lặp lại an toàn (có giới hạn) khi phát hiện thiếu phiên bản, `syncId` hết hạn hoặc `resetRequired`.
  Future<void> _runSyncLoop({required int seq, required int attemptSeq}) async {
    _syncInFlight = true;
    final requestedId = _requestedConversationId;
    if (requestedId == null || requestedId.isEmpty) {
      _syncInFlight = false;
      return;
    }
    _viewId ??= _nextViewId();

    for (var recovery = 0; recovery <= _maxSyncRecoveryAttempts; recovery++) {
      if (_isStale(seq, attemptSeq)) return;

      _isBuffering = true;
      _bufferOverflowed = false;
      _bufferedUpdates.clear();
      _bufferedStreams.clear();

      final activeViewId = _viewId!;
      final currentCursor = _cursor;
      final watchAck = await _watchUntilStarted(
        seq: seq,
        attemptSeq: attemptSeq,
        conversationId: requestedId,
        viewId: activeViewId,
        cursor: currentCursor,
      );

      if (_isStale(seq, attemptSeq)) {
        // Nếu server đã kịp join room với rootId khác requestedId cho viewId cũ thì rời sạch bằng viewId cũ.
        if (watchAck != null &&
            watchAck.ok &&
            watchAck.rootId.isNotEmpty &&
            watchAck.rootId != requestedId &&
            _isSocketLive &&
            !_disposed) {
          _gateway.emit('conversation:unwatch', {
            'viewId': activeViewId,
            'conversationId': watchAck.rootId,
          });
        }
        return;
      }

      if (watchAck == null) {
        _failSync('Không đồng bộ được hội thoại (hết thời gian chờ)');
        return;
      }

      // Bỏ qua ACK mang viewId khác (tránh race khi đổi room nhanh).
      if (watchAck.viewId.isNotEmpty && watchAck.viewId != activeViewId) {
        return;
      }

      if (!watchAck.ok) {
        if (_isClosedError(watchAck.errorCode, watchAck.error)) {
          _closeSubscription(watchAck.error);
          return;
        }
        if (watchAck.resetRequired && _cursor != null) {
          _cursor = null;
          _resetReason = watchAck.reason.isNotEmpty
              ? watchAck.reason
              : watchAck.error;
          continue;
        }
        _failSync(
          watchAck.error.isNotEmpty
              ? watchAck.error
              : 'Không thể theo dõi hội thoại',
        );
        return;
      }

      final resolvedRootId = watchAck.rootId.isNotEmpty
          ? watchAck.rootId
          : requestedId;
      _rootId = resolvedRootId;
      _filterBuffersForRoot(resolvedRootId);

      final pageResult = await _fetchAndCommitSyncPages(
        ack: watchAck,
        rootId: resolvedRootId,
        seq: seq,
        attemptSeq: attemptSeq,
      );
      if (_isStale(seq, attemptSeq)) return;

      switch (pageResult.outcome) {
        case _PageSyncOutcome.committed:
          break;
        case _PageSyncOutcome.retryDelta:
          continue;
        case _PageSyncOutcome.retryReset:
          _cursor = null;
          _resetReason = pageResult.reason;
          continue;
        case _PageSyncOutcome.closed:
          _closeSubscription(pageResult.error);
          return;
        case _PageSyncOutcome.failed:
          _failSync(pageResult.error);
          return;
      }

      // Xả các event đã đến trong lúc chờ ACK và tải trang.
      final drainResult = _drainBufferedUpdates();
      if (drainResult == _DrainOutcome.resetRequired) {
        _cursor = null;
        continue;
      }
      if (drainResult == _DrainOutcome.gap ||
          drainResult == _DrainOutcome.overflow) {
        continue;
      }

      // Chốt bằng conversation:head để bảo đảm không sót phiên bản cuối.
      final headAck = await _requestHead(resolvedRootId);
      if (_isStale(seq, attemptSeq)) return;

      if (headAck == null) {
        _failSync('Không xác nhận được phiên bản mới nhất (hết thời gian chờ)');
        return;
      }
      if (!headAck.ok) {
        if (_isClosedError(headAck.errorCode, headAck.error)) {
          _closeSubscription(headAck.error);
          return;
        }
        _failSync(
          headAck.error.isNotEmpty
              ? headAck.error
              : 'Không xác nhận được phiên bản mới nhất',
        );
        return;
      }

      // Xả thêm mọi event đến trong lúc chờ head ACK.
      final postHeadDrain = _drainBufferedUpdates();
      if (postHeadDrain == _DrainOutcome.resetRequired) {
        _cursor = null;
        continue;
      }
      if (postHeadDrain == _DrainOutcome.gap ||
          postHeadDrain == _DrainOutcome.overflow) {
        continue;
      }

      if (_needsCatchUpToHead(headAck.throughCursor)) {
        continue;
      }

      // Đã bắt kịp hoàn toàn: mở khóa UI và xả stream đã đệm.
      _isBuffering = false;
      _syncInFlight = false;
      _errorMessage = null;
      _phase = ConversationSyncPhase.synced;
      _drainBufferedStreams();
      _publishState();
      return;
    }

    if (!_isStale(seq, attemptSeq)) {
      _failSync('Chưa đồng bộ kịp trạng thái mới nhất của hội thoại');
    }
  }

  Future<_PageSyncResult> _fetchAndCommitSyncPages({
    required ConversationWatchAck ack,
    required String rootId,
    required int seq,
    required int attemptSeq,
  }) async {
    var isReset = ack.resetRequired;
    var isLatest = ack.mode == 'latest' || isReset || _cursor == null;
    var resetReason = ack.reason.isNotEmpty ? ack.reason : null;

    // Trường hợp không có syncId: chỉ chấp nhận nếu đã trùng mốc (delta rỗng) hoặc latest trống.
    if (ack.syncId.isEmpty) {
      if (!isLatest &&
          ack.throughCursor.isNotEmpty &&
          ack.throughCursor != _cursor) {
        return const _PageSyncResult.failed(
          'Thiếu mã phiên đồng bộ từ máy chủ',
        );
      }
      if (isLatest) {
        _steps = const [];
        _tombstoneStepIds.clear();
        _hasMoreOlderSteps = false;
        if (_session != null) {
          _session = _session!.copyWith(steps: _steps);
        }
      }
      if (ack.throughCursor.isNotEmpty) {
        _setCursor(ack.throughCursor);
      }
      _hasSyncedOnce = true;
      _resetReason = resetReason;
      _bumpRenderVersion();
      return const _PageSyncResult.committed();
    }

    // Dựng vùng đệm tạm: chỉ commit và tiến cursor khi tải trọn vẹn mọi trang (hasMore == false).
    var stagedSteps = isLatest ? <AgentStep>[] : List<AgentStep>.from(_steps);
    final stagedTombstones = isLatest
        ? <String>{}
        : Set<String>.from(_tombstoneStepIds);
    ConversationSession? stagedSession = isLatest ? null : _session;
    ChatTurnStreamState? stagedStream;
    var stagedHasStream = false;
    var effectiveThroughCursor = ack.throughCursor;

    String? pageToken;
    while (true) {
      ConversationSyncPage? page;
      try {
        page = await _fetchSyncPage(
          address: _serverAddress,
          syncId: ack.syncId,
          pageToken: pageToken,
        );
      } catch (_) {
        page = null;
      }

      if (_isStale(seq, attemptSeq)) {
        return const _PageSyncResult.failed('');
      }

      if (page == null) {
        return const _PageSyncResult.failed(
          'Mất kết nối khi tải dữ liệu hội thoại',
        );
      }

      if (!page.ok) {
        if (_isClosedError(
          page.errorCode,
          page.error,
          httpStatus: page.httpStatus,
        )) {
          return _PageSyncResult.closed(page.error);
        }
        if (page.resetRequired) {
          return _PageSyncResult.retryReset(
            page.reason.isNotEmpty ? page.reason : page.error,
          );
        }
        if (_isExpiredSyncError(
          page.errorCode,
          page.error,
          httpStatus: page.httpStatus,
        )) {
          return const _PageSyncResult.retryDelta();
        }
        return _PageSyncResult.failed(
          page.error.isNotEmpty ? page.error : 'Đồng bộ hội thoại thất bại',
        );
      }

      if (page.rootId.isNotEmpty && page.rootId != rootId) {
        return const _PageSyncResult.failed(
          'Phản hồi đồng bộ không khớp hội thoại đang mở',
        );
      }

      if (page.resetRequired && !isLatest) {
        isLatest = true;
        isReset = true;
        resetReason = page.reason.isNotEmpty ? page.reason : resetReason;
        stagedSteps = <AgentStep>[];
        stagedTombstones.clear();
        stagedSession = null;
      }

      for (final removedId in page.removedStepIds) {
        stagedTombstones.add(removedId);
      }
      for (final step in page.upserts) {
        stagedTombstones.remove(stepKey(step));
        if (step.stepId.isNotEmpty) stagedTombstones.remove(step.stepId);
      }
      stagedSteps = applyStepDelta(
        stagedSteps,
        upserts: page.upserts,
        removedStepIds: page.removedStepIds,
      );

      if (page.session != null) {
        stagedSession = _mergeSessionMetadata(
          stagedSession,
          page.session!,
          stagedSteps,
        );
      }
      if (page.hasStream) {
        stagedHasStream = true;
        stagedStream = page.stream;
      }
      if (page.throughCursor.isNotEmpty) {
        effectiveThroughCursor = page.throughCursor;
      }

      if (!page.hasMore) break;
      final nextToken = page.nextPageToken;
      if (nextToken == null || nextToken.isEmpty || nextToken == pageToken) {
        return const _PageSyncResult.failed(
          'Trang đồng bộ tiếp theo không hợp lệ',
        );
      }
      pageToken = nextToken;
    }

    // Đã nhận đủ mọi trang: commit nguyên tử và tiến cursor.
    _steps = List<AgentStep>.unmodifiable(stagedSteps);
    _tombstoneStepIds
      ..clear()
      ..addAll(stagedTombstones);
    if (stagedSession != null) {
      _session = stagedSession.copyWith(steps: _steps);
    } else if (_session != null) {
      _session = _session!.copyWith(steps: _steps);
    }
    if (stagedHasStream) {
      _activeStream = stagedStream;
      // Bỏ các gói stream đệm cũ hơn ảnh chụp stream chính thức từ GET /api/conversation/sync
      // để token cũ không dựng lại trạng thái đang chạy khi lượt đã kết thúc.
      _bufferedStreams.clear();
      if (stagedStream == null || !stagedStream.isRunning) {
        _cancelStreamTimer();
        _pendingStreamEvent = null;
      }
    }
    if (isLatest) {
      _hasMoreOlderSteps = _steps.isNotEmpty;
      _appliedCursorOrder.clear();
      _appliedCursors.clear();
    }
    if (effectiveThroughCursor.isNotEmpty) {
      _setCursor(effectiveThroughCursor);
    }
    _hasSyncedOnce = true;
    _resetReason = isReset ? resetReason : null;
    _bumpRenderVersion();
    _publishState();
    return const _PageSyncResult.committed();
  }

  void _onUpdateRaw(dynamic raw) {
    if (_disposed || _phase == ConversationSyncPhase.blank) return;
    if (_phase == ConversationSyncPhase.closed) return;
    final map = _extractJsonMap(raw);
    if (map == null) return;
    final event = ConversationUpdateEvent.fromJson(map);
    if (event.rootId.isEmpty) return;

    // Nếu đã biết rootId thì lọc ngay các room khác.
    if (_rootId != null && _rootId!.isNotEmpty && event.rootId != _rootId) {
      return;
    }

    if (_isBuffering || _syncInFlight) {
      if (_bufferedUpdates.length >= _maxBufferedUpdates) {
        _bufferOverflowed = true;
        return;
      }
      _bufferedUpdates.add(event);
      return;
    }

    if (_phase != ConversationSyncPhase.synced) return;

    if (event.resetRequired) {
      _cursor = null;
      _resetReason = event.reason.isNotEmpty ? event.reason : null;
      _phase = ConversationSyncPhase.resyncing;
      _publishState();
      unawaited(
        _runSyncLoop(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq),
      );
      return;
    }

    if (_isDuplicateOrStaleUpdate(event)) return;

    if (_cursor != null && event.fromCursor == _cursor) {
      _applyUpdateEvent(event);
      _publishState();
      return;
    }

    // Thiếu phiên bản (gap): giữ khóa ngay, không tiến cursor và yêu cầu bù từ mốc liên tục cuối cùng.
    _phase = ConversationSyncPhase.resyncing;
    _errorMessage = null;
    _publishState();
    unawaited(_runSyncLoop(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq));
  }

  void _onStreamRaw(dynamic raw) {
    if (_disposed || _phase == ConversationSyncPhase.blank) return;
    if (_phase == ConversationSyncPhase.closed) return;
    final map = _extractJsonMap(raw);
    if (map == null) return;
    final event = ConversationStreamEvent.fromJson(map);
    if (event.rootId.isEmpty) return;
    if (_rootId != null && _rootId!.isNotEmpty && event.rootId != _rootId) {
      return;
    }

    if (_isBuffering || _syncInFlight) {
      _bufferedStreams.add(event);
      return;
    }
    if (_phase != ConversationSyncPhase.synced) return;
    _handleStreamEvent(event);
  }

  void _handleStreamEvent(ConversationStreamEvent event) {
    final turnId = event.turnId;
    if (turnId.isNotEmpty) {
      if (_endedTurnIds.contains(turnId)) return;
      final lastSeq = _lastStreamSeqByTurn[turnId];
      if (lastSeq != null && event.streamSeq <= lastSeq) return;
      _recordTurnSeq(turnId, event.streamSeq);
    }

    final incoming = event.stream;
    final isTerminal = incoming == null || !incoming.isRunning;
    if (isTerminal && turnId.isNotEmpty) {
      _recordEndedTurn(turnId);
    }

    final isUrgent =
        isTerminal ||
        incoming.permissionRequest != null ||
        incoming.awaitingAnswer ||
        incoming.needsVerification ||
        incoming.error.isNotEmpty ||
        _streamFlushInterval <= Duration.zero;

    _pendingStreamEvent = event;
    if (isUrgent) {
      _flushPendingStream();
      return;
    }
    _streamFlushTimer ??= Timer(_streamFlushInterval, _flushPendingStream);
  }

  void _flushPendingStream() {
    _cancelStreamTimer();
    if (_disposed || _phase != ConversationSyncPhase.synced) {
      _pendingStreamEvent = null;
      return;
    }
    final event = _pendingStreamEvent;
    _pendingStreamEvent = null;
    if (event == null) return;
    if (_rootId != null && event.rootId != _rootId) return;

    _activeStream = event.stream;
    _messageFlowEventSeq++;
    _bumpRenderVersion();
    _publishState();
  }

  void _drainBufferedStreams() {
    if (_bufferedStreams.isEmpty) return;
    final batch = List<ConversationStreamEvent>.of(_bufferedStreams);
    _bufferedStreams.clear();
    for (final event in batch) {
      if (_rootId != null && event.rootId != _rootId) continue;
      final turnId = event.turnId;
      if (turnId.isNotEmpty) {
        if (_endedTurnIds.contains(turnId)) continue;
        final lastSeq = _lastStreamSeqByTurn[turnId];
        if (lastSeq != null && event.streamSeq <= lastSeq) continue;
        _recordTurnSeq(turnId, event.streamSeq);
      }
      final incoming = event.stream;
      if ((incoming == null || !incoming.isRunning) && turnId.isNotEmpty) {
        _recordEndedTurn(turnId);
      }
      _activeStream = incoming;
      _messageFlowEventSeq++;
      _bumpRenderVersion();
    }
  }

  _DrainOutcome _drainBufferedUpdates() {
    if (_bufferOverflowed) {
      _bufferedUpdates.clear();
      return _DrainOutcome.overflow;
    }

    for (final e in _bufferedUpdates) {
      if (e.resetRequired) {
        _resetReason = e.reason.isNotEmpty ? e.reason : _resetReason;
        _bufferedUpdates.clear();
        return _DrainOutcome.resetRequired;
      }
    }

    var progressed = true;
    while (progressed && _bufferedUpdates.isNotEmpty) {
      progressed = false;
      for (var i = 0; i < _bufferedUpdates.length; i++) {
        final event = _bufferedUpdates[i];
        if (_isDuplicateOrStaleUpdate(event)) {
          _bufferedUpdates.removeAt(i);
          progressed = true;
          break;
        }
        if (_cursor != null && event.fromCursor == _cursor) {
          _bufferedUpdates.removeAt(i);
          _applyUpdateEvent(event);
          progressed = true;
          break;
        }
      }
    }

    _bufferedUpdates.removeWhere(_isDuplicateOrStaleUpdate);
    if (_bufferedUpdates.isNotEmpty) {
      _bufferedUpdates.clear();
      return _DrainOutcome.gap;
    }
    return _DrainOutcome.clean;
  }

  void _applyUpdateEvent(ConversationUpdateEvent event) {
    for (final id in event.removedStepIds) {
      _tombstoneStepIds.add(id);
    }
    for (final step in event.upserts) {
      _tombstoneStepIds.remove(stepKey(step));
      if (step.stepId.isNotEmpty) _tombstoneStepIds.remove(step.stepId);
    }

    final updatedSteps = applyStepDelta(
      _steps,
      upserts: event.upserts,
      removedStepIds: event.removedStepIds,
    );
    _steps = List<AgentStep>.unmodifiable(updatedSteps);

    if (event.session != null) {
      _session = _mergeSessionMetadata(_session, event.session!, _steps);
    } else if (_session != null) {
      _session = _session!.copyWith(steps: _steps);
    }

    if (event.hasStream) {
      _activeStream = event.stream;
      if (event.stream == null || !event.stream!.isRunning) {
        _cancelStreamTimer();
        _pendingStreamEvent = null;
      }
    }

    if (event.toCursor.isNotEmpty) {
      _setCursor(event.toCursor);
    }
    _messageFlowEventSeq++;
    _bumpRenderVersion();
  }

  void _filterBuffersForRoot(String rootId) {
    _bufferedUpdates.removeWhere((e) => e.rootId != rootId);
    _bufferedStreams.removeWhere((e) => e.rootId != rootId);
  }

  bool _isDuplicateOrStaleUpdate(ConversationUpdateEvent event) {
    final cur = _cursor;
    if (cur == null || cur.isEmpty) return false;
    if (event.toCursor.isNotEmpty && event.toCursor == cur) return true;
    if (event.toCursor.isNotEmpty && _appliedCursors.contains(event.toCursor)) {
      return true;
    }
    if (event.toCursor.isNotEmpty) {
      final cmp = _compareCursorVersions(event.toCursor, cur);
      if (cmp != null && cmp <= 0) return true;
    }
    return false;
  }

  bool _needsCatchUpToHead(String headCursor) {
    if (headCursor.isEmpty) return false;
    final cur = _cursor;
    if (cur == null || cur.isEmpty) return true;
    if (headCursor == cur) return false;
    final cmp = _compareCursorVersions(cur, headCursor);
    // Nếu cur đã vượt trước headCursor (nhờ event live vừa áp dụng trong lúc chờ head ACK) thì không thiếu.
    if (cmp != null && cmp > 0) return false;
    return true;
  }

  void _setCursor(String cursor) {
    _cursor = cursor;
    if (_appliedCursors.add(cursor)) {
      _appliedCursorOrder.addLast(cursor);
      while (_appliedCursorOrder.length > _maxTrackedCursors) {
        final oldest = _appliedCursorOrder.removeFirst();
        _appliedCursors.remove(oldest);
      }
    }
  }

  void _recordTurnSeq(String turnId, int seq) {
    if (!_lastStreamSeqByTurn.containsKey(turnId)) {
      _turnSeqOrder.addLast(turnId);
      while (_turnSeqOrder.length > _maxTrackedTurns) {
        final oldest = _turnSeqOrder.removeFirst();
        _lastStreamSeqByTurn.remove(oldest);
      }
    }
    _lastStreamSeqByTurn[turnId] = seq;
  }

  void _recordEndedTurn(String turnId) {
    if (_endedTurnIds.add(turnId)) {
      _endedTurnOrder.addLast(turnId);
      while (_endedTurnOrder.length > _maxTrackedTurns) {
        final oldest = _endedTurnOrder.removeFirst();
        _endedTurnIds.remove(oldest);
      }
    }
  }

  /// Hội thoại vừa tạo: lượt đang chạy nhưng transcript chưa ghi xuống đĩa, server trả `pending`.
  /// Thử lại theo khoảng ngắn và có giới hạn, phase giữ `loading`. Hết lượt thì trả ack `pending`
  /// để `_runSyncLoop` báo lỗi kèm nút "Thử lại" (không đóng hội thoại như `not_found`).
  Future<ConversationWatchAck?> _watchUntilStarted({
    required int seq,
    required int attemptSeq,
    required String conversationId,
    required String viewId,
    String? cursor,
  }) async {
    var ack = await _requestWatch(
      conversationId: conversationId,
      viewId: viewId,
      cursor: cursor,
    );
    var retries = 0;
    while (ack != null &&
        !ack.ok &&
        ack.errorCode == 'pending' &&
        retries < _maxStartingWatchRetries) {
      retries++;
      await Future<void>.delayed(_startingWatchRetryDelay);
      if (_isStale(seq, attemptSeq)) return ack;
      ack = await _requestWatch(
        conversationId: conversationId,
        viewId: viewId,
        cursor: cursor,
      );
    }
    return ack;
  }

  Future<ConversationWatchAck?> _requestWatch({
    required String conversationId,
    required String viewId,
    String? cursor,
  }) async {
    try {
      final payload = <String, dynamic>{
        'conversationId': conversationId,
        'viewId': viewId,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      };
      final raw = await _gateway
          .emitWithAck('conversation:watch', payload)
          .timeout(_ackTimeout);
      final map = _extractJsonMap(raw);
      if (map == null) return null;
      return ConversationWatchAck.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  Future<ConversationHeadAck?> _requestHead(String rootId) async {
    try {
      final raw = await _gateway
          .emitWithAck('conversation:head', {
            'conversationId': rootId,
            'rootId': rootId,
            if (_viewId != null && _viewId!.isNotEmpty) 'viewId': _viewId,
          })
          .timeout(_ackTimeout);
      final map = _extractJsonMap(raw);
      if (map == null) return null;
      return ConversationHeadAck.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  void _failSync(String message) {
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _phase = _isSocketLive
        ? ConversationSyncPhase.error
        : ConversationSyncPhase.disconnected;
    _errorMessage = _isSocketLive ? message : null;
    _publishState();
  }

  void _closeSubscription(String message) {
    _unwatchActiveRoom();
    _syncAttemptSeq++;
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _cancelStreamTimer();
    _pendingStreamEvent = null;
    _activeStream = null;
    _viewId = null;
    _phase = ConversationSyncPhase.closed;
    _errorMessage = message.isNotEmpty
        ? message
        : 'Hội thoại không còn tồn tại hoặc không có quyền truy cập';
    _bumpRenderVersion();
    _publishState();
  }

  bool _isStale(int seq, int attemptSeq) =>
      _disposed || seq != _selectionSeq || attemptSeq != _syncAttemptSeq;

  void _bumpRenderVersion() {
    _renderVersion++;
  }

  void _publishState() {
    if (_disposed) return;
    _state = ConversationSyncState(
      phase: _phase,
      isSocketLive: _isSocketLive,
      requestedConversationId: _requestedConversationId,
      rootId: _rootId,
      viewId: _viewId,
      cursor: _cursor,
      session: _session,
      steps: _steps,
      activeStream: _activeStream,
      hasSyncedOnce: _hasSyncedOnce,
      isLoadingOlderSteps: _isLoadingOlderSteps,
      hasMoreOlderSteps: _hasMoreOlderSteps,
      olderStepsError: _olderStepsError,
      errorMessage: _errorMessage,
      resetReason: _resetReason,
      renderVersion: _renderVersion,
      selectionSeq: _selectionSeq,
      messageFlowEventSeq: _messageFlowEventSeq,
    );
    if (!_stateController.isClosed) {
      _stateController.add(_state);
    }
    notifyListeners();
  }
}

/// Gộp metadata từ server vào [ConversationSession] hiện có, luôn giữ nguyên [steps] đã đồng bộ.
ConversationSession _mergeSessionMetadata(
  ConversationSession? existing,
  ConversationSession incoming,
  List<AgentStep> steps,
) {
  if (existing == null) {
    return incoming.copyWith(steps: steps);
  }
  final lanes = (incoming.lanesLoaded || incoming.subagentLanes.isNotEmpty)
      ? incoming.subagentLanes
      : (incoming.status == AgentStatus.running
            ? existing.subagentLanes
            : [
                for (final l in existing.subagentLanes)
                  l.settledFor(incoming.status),
              ]);
  final members = (incoming.lanesLoaded || incoming.mergedMembers.isNotEmpty)
      ? incoming.mergedMembers
      : (incoming.status == AgentStatus.running
            ? existing.mergedMembers
            : [
                for (final m in existing.mergedMembers)
                  m.status == AgentStatus.running
                      ? m.copyWith(status: incoming.status)
                      : m,
              ]);
  final files = (incoming.lanesLoaded || incoming.filesTouched.isNotEmpty)
      ? incoming.filesTouched
      : existing.filesTouched;
  final commands = (incoming.lanesLoaded || incoming.commandsRun.isNotEmpty)
      ? incoming.commandsRun
      : existing.commandsRun;

  return incoming.copyWith(
    steps: steps,
    subagentLanes: lanes,
    lanesLoaded: incoming.lanesLoaded || existing.lanesLoaded,
    mergedMembers: members,
    filesTouched: files,
    commandsRun: commands,
  );
}

/// Đọc payload Socket.IO ACK/event thành Map, mở gói mảng một phần tử nếu `socket_io_client` bọc trong List.
Map<String, dynamic>? _extractJsonMap(dynamic raw) {
  if (raw == null) return null;
  if (raw is List) {
    if (raw.isEmpty) return null;
    return asJsonMap(raw.first);
  }
  return asJsonMap(raw);
}

/// So sánh hai chuỗi cursor cùng thế hệ (vd. `"120"` vs `"245"`, hoặc `"g1:120"` vs `"g1:245"`).
/// Trả về `null` nếu khác thế hệ hoặc không tách được phiên bản số.
int? _compareCursorVersions(String a, String b) {
  final pa = _splitCursor(a);
  final pb = _splitCursor(b);
  if (pa == null || pb == null) return null;
  if (pa.$1 != pb.$1) return null;
  return pa.$2.compareTo(pb.$2);
}

(String, int)? _splitCursor(String cursor) {
  if (cursor.isEmpty) return null;
  final sep = cursor.lastIndexOf(':');
  if (sep < 0) {
    final numVal = int.tryParse(cursor);
    return numVal == null ? null : ('', numVal);
  }
  final prefix = cursor.substring(0, sep);
  final numVal = int.tryParse(cursor.substring(sep + 1));
  return numVal == null ? null : (prefix, numVal);
}

bool _isClosedError(String errorCode, String error, {int? httpStatus}) {
  if (httpStatus == 403 || httpStatus == 404) return true;
  final code = errorCode.toLowerCase();
  if (code == 'not_found' ||
      code == 'deleted' ||
      code == 'forbidden' ||
      code == 'unauthorized') {
    return true;
  }
  return false;
}

bool _isExpiredSyncError(String errorCode, String error, {int? httpStatus}) {
  if (httpStatus == 410) return true;
  final code = errorCode.toLowerCase();
  return code == 'sync_expired' || code == 'expired';
}

enum _DrainOutcome { clean, gap, overflow, resetRequired }

enum _PageSyncOutcome { committed, retryDelta, retryReset, closed, failed }

class _PageSyncResult {
  const _PageSyncResult._(this.outcome, {this.error = '', this.reason});

  const _PageSyncResult.committed() : this._(_PageSyncOutcome.committed);
  const _PageSyncResult.retryDelta() : this._(_PageSyncOutcome.retryDelta);
  const _PageSyncResult.retryReset(String? reason)
    : this._(_PageSyncOutcome.retryReset, reason: reason);
  const _PageSyncResult.closed(String error)
    : this._(_PageSyncOutcome.closed, error: error);
  const _PageSyncResult.failed(String error)
    : this._(_PageSyncOutcome.failed, error: error);

  final _PageSyncOutcome outcome;
  final String error;
  final String? reason;
}

/// Quản lý vòng đời đăng ký room `bridge-peer:<id>` cho conversation máy phụ chưa liên kết.
///
/// - Gắn listener `bridge:conversation:{update,stream,resync,gone}` trước khi emit `bridge:watch`.
/// - Khi mở lần đầu: emit `bridge:watch {conversationId}` (ACK) rồi tải chi tiết qua `GET /api/bridge/session`.
/// - Khi live: áp dụng delta `bridge:conversation:update` nối tiếp theo [cursor] và stream
///   `bridge:conversation:stream` (chống trùng, lọc gói cũ theo `turnId`/`streamSeq`).
/// - Khi rời conversation, đổi server, ngắt kết nối hoặc dispose: emit `bridge:unwatch`.
/// - Khi kết nối lại hoặc app resume: watch lại kèm [cursor] đã áp dụng, KHÔNG tải lại toàn bộ
///   nếu không nhận `bridge:conversation:resync` hoặc không phát hiện thiếu phiên bản (gap).
class BridgePeerWatchController extends ChangeNotifier {
  BridgePeerWatchController({
    required SocketTransport gateway,
    required this._serverAddress,
    required this._fetchPeerSession,
    this._watchTransport,
    this._ackTimeout = const Duration(seconds: 10),
    this._streamFlushInterval = const Duration(milliseconds: 100),
    this._maxBufferedUpdates = 128,
    bool? initialSocketLive,
    bool initialPeerConnected = true,
  }) : _gateway = gateway,
       _isPeerConnected = initialPeerConnected {
    _isSocketLive = initialSocketLive ?? gateway.connected;
    _state = ConversationSyncState(
      phase: ConversationSyncPhase.blank,
      isSocketLive: _isSocketLive,
    );

    // Gắn listener trước mọi lệnh `bridge:watch` để không bỏ lỡ gói đến ngay sau khi server join room.
    if (_watchTransport != null) {
      _updateSub = _watchTransport.peerConversationUpdateStream.listen(
        _onUpdateMap,
      );
      _streamSub = _watchTransport.peerConversationStreamEvents.listen(
        _onStreamMap,
      );
      _resyncSub = _watchTransport.peerConversationResyncStream.listen(
        _onResyncNotice,
      );
      _goneSub = _watchTransport.peerConversationGoneStream.listen(
        _onGoneNotice,
      );
    } else {
      _updateSub = _gateway
          .on('bridge:conversation:update')
          .listen(_onUpdateRaw);
      _streamSub = _gateway
          .on('bridge:conversation:stream')
          .listen(_onStreamRaw);
      _resyncSub = _gateway
          .on('bridge:conversation:resync')
          .listen(_onResyncRaw);
      _goneSub = _gateway.on('bridge:conversation:gone').listen(_onGoneRaw);
    }
    _statusSub = _gateway.statusStream.listen(setSocketLive);
    _connectSub = _gateway.connectEvents.listen((_) => _onSocketConnectEvent());
  }

  static const int _maxTrackedCursors = 256;
  static const int _maxTrackedTurns = 32;

  final SocketTransport _gateway;
  final BridgePeerWatchTransport? _watchTransport;
  String _serverAddress;
  final BridgePeerSessionFetcher _fetchPeerSession;
  final Duration _ackTimeout;
  final Duration _streamFlushInterval;
  final int _maxBufferedUpdates;

  late final StreamSubscription<dynamic> _updateSub;
  late final StreamSubscription<dynamic> _streamSub;
  late final StreamSubscription<dynamic> _resyncSub;
  late final StreamSubscription<dynamic> _goneSub;
  late final StreamSubscription<bool> _statusSub;
  late final StreamSubscription<void> _connectSub;

  final StreamController<ConversationSyncState> _stateController =
      StreamController<ConversationSyncState>.broadcast();

  bool _disposed = false;
  bool _isSocketLive = false;
  bool _isPeerConnected = true;
  bool _watchRequested = false;
  bool _needsResyncOnConnect = false;
  bool _needsDetailResync = false;
  bool _syncInFlight = false;
  bool _isBuffering = false;
  bool _bufferOverflowed = false;
  bool _resyncRequestedWhileBuffering = false;

  int _selectionSeq = 0;
  int _syncAttemptSeq = 0;
  int _renderVersion = 0;
  int _messageFlowEventSeq = 0;

  ConversationSyncPhase _phase = ConversationSyncPhase.blank;
  String? _conversationId;
  String? _rootId;
  String? _cursor;
  ConversationSession? _session;
  List<AgentStep> _steps = const [];
  ChatTurnStreamState? _activeStream;
  bool _hasSyncedOnce = false;
  String? _errorMessage;
  String? _resetReason;

  final List<ConversationUpdateEvent> _bufferedUpdates = [];
  final List<ConversationStreamEvent> _bufferedStreams = [];
  final Set<String> _tombstoneStepIds = {};
  final Queue<String> _appliedCursorOrder = Queue<String>();
  final Set<String> _appliedCursors = {};

  final Map<String, int> _lastStreamSeqByTurn = {};
  final Queue<String> _turnSeqOrder = Queue<String>();
  final Set<String> _endedTurnIds = {};
  final Queue<String> _endedTurnOrder = Queue<String>();
  ConversationStreamEvent? _pendingStreamEvent;
  Timer? _streamFlushTimer;

  late ConversationSyncState _state;

  ConversationSyncState get state => _state;
  Stream<ConversationSyncState> get stateStream => _stateController.stream;

  String get serverAddress => _serverAddress;
  ConversationSyncPhase get phase => _state.phase;
  ConversationSession? get session => _state.session;
  List<AgentStep> get steps => _state.steps;
  ChatTurnStreamState? get activeStream => _state.activeStream;
  String? get conversationId => _state.requestedConversationId;
  String? get rootId => _state.rootId;
  String? get cursor => _state.cursor;
  bool get isPeerConnected => _isPeerConnected;
  bool get canInteract => _state.canInteract && _isPeerConnected;
  bool get isLocked => !canInteract;
  bool get isBusy => _state.isBusy;
  bool get canRetry =>
      _state.phase == ConversationSyncPhase.error &&
      _canConnect &&
      _conversationId != null;
  String? get blockedReason {
    if (canInteract) return null;
    if (!_isSocketLive || !_isPeerConnected) return 'Mất kết nối';
    return _state.blockedReason;
  }

  bool get _canConnect => _isSocketLive && _isPeerConnected;

  bool get _hasActiveSelection =>
      _phase != ConversationSyncPhase.blank &&
      _conversationId != null &&
      _conversationId!.isNotEmpty;

  /// Mở và theo dõi một conversation máy phụ chưa liên kết qua room `bridge-peer:<id>`.
  Future<void> openPeerConversation(
    String conversationId, {
    ConversationSession? seedSummary,
    bool force = false,
  }) async {
    if (_disposed) return;
    final trimmed = conversationId.trim();
    if (trimmed.isEmpty) {
      leavePeerConversation();
      return;
    }

    final sameSelection =
        !force &&
        _phase != ConversationSyncPhase.blank &&
        _phase != ConversationSyncPhase.error &&
        _phase != ConversationSyncPhase.closed &&
        (_conversationId == trimmed || _rootId == trimmed);
    if (sameSelection) {
      if (seedSummary != null && _session == null) {
        _session = _normalizePeerSessionMetadata(null, seedSummary, _steps);
        _bumpRenderVersion();
        _publishState();
      }
      return;
    }

    _unwatchActivePeerRoom();
    final seq = ++_selectionSeq;
    _syncAttemptSeq++;
    _resetSelectionState();

    _conversationId = trimmed;
    _needsDetailResync = true;
    _session = seedSummary != null
        ? _normalizePeerSessionMetadata(null, seedSummary, const [])
        : null;
    _phase = _canConnect
        ? ConversationSyncPhase.loading
        : ConversationSyncPhase.disconnected;
    _needsResyncOnConnect = !_canConnect;
    _bumpRenderVersion();
    _publishState();

    if (!_canConnect) return;
    await _runWatchSync(
      seq: seq,
      attemptSeq: ++_syncAttemptSeq,
      fetchDetail: true,
    );
  }

  /// Rời conversation máy phụ hiện tại (khi chuyển sang hội thoại local, tạo chat mới hoặc đổi server).
  void leavePeerConversation() {
    if (_disposed) return;
    if (_phase == ConversationSyncPhase.blank &&
        !_watchRequested &&
        _conversationId == null) {
      return;
    }
    _unwatchActivePeerRoom();
    _selectionSeq++;
    _syncAttemptSeq++;
    _resetSelectionState();
    _phase = ConversationSyncPhase.blank;
    _needsResyncOnConnect = false;
    _bumpRenderVersion();
    _publishState();
  }

  /// Cập nhật trạng thái Socket.IO tới server máy chính.
  void setSocketLive(bool live) {
    if (_disposed) return;
    if (live) {
      _handleConnectionReady(socketLive: true);
    } else {
      _handleDisconnected(socketLost: true);
    }
  }

  /// Cập nhật trạng thái cầu nối tới máy phụ (`bridge:status`).
  void setPeerConnected(bool connected) {
    if (_disposed) return;
    if (connected) {
      _handleConnectionReady(peerConnected: true);
    } else {
      _handleDisconnected(peerLost: true);
    }
  }

  /// App quay lại từ nền: watch lại kèm cursor đã áp dụng, chỉ tải lại chi tiết khi cần.
  Future<void> onAppResume() async {
    if (_disposed) return;
    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) return;
    if (!_canConnect) {
      if (_phase != ConversationSyncPhase.disconnected) {
        _phase = ConversationSyncPhase.disconnected;
        _needsResyncOnConnect = true;
        _publishState();
      }
      return;
    }
    if (_syncInFlight) return;
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _errorMessage = null;
    _publishState();
    await _runWatchSync(
      seq: _selectionSeq,
      attemptSeq: ++_syncAttemptSeq,
      fetchDetail: !_hasSyncedOnce || _needsDetailResync,
    );
  }

  /// Thử lại đồng bộ sau khi lỗi hoặc hết thời gian chờ.
  Future<void> retrySync() async {
    if (_disposed) return;
    if (_conversationId == null || _phase == ConversationSyncPhase.blank) {
      return;
    }
    if (!_canConnect) {
      _phase = ConversationSyncPhase.disconnected;
      _needsResyncOnConnect = true;
      _publishState();
      return;
    }
    _errorMessage = null;
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _publishState();
    await _runWatchSync(
      seq: _selectionSeq,
      attemptSeq: ++_syncAttemptSeq,
      fetchDetail: !_hasSyncedOnce || _needsDetailResync,
    );
  }

  /// Phản ứng khi conversation đang xem bị xóa.
  void handleSessionRemoved(String id) {
    if (_disposed || _phase == ConversationSyncPhase.blank) return;
    if (id == _conversationId || id == _rootId) {
      _closeSubscription('Hội thoại máy phụ đã bị xóa');
    }
  }

  /// Đổi server máy chính: emit `bridge:unwatch`, hủy mọi tác vụ cũ và đưa về trạng thái trống.
  void updateServerAddress(String address) {
    if (_disposed || _serverAddress == address) return;
    _serverAddress = address;
    leavePeerConversation();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _unwatchActivePeerRoom();
    _disposed = true;
    _selectionSeq++;
    _syncAttemptSeq++;
    _cancelStreamTimer();
    unawaited(_updateSub.cancel());
    unawaited(_streamSub.cancel());
    unawaited(_resyncSub.cancel());
    unawaited(_goneSub.cancel());
    unawaited(_statusSub.cancel());
    unawaited(_connectSub.cancel());
    unawaited(_stateController.close());
    super.dispose();
  }

  void _resetSelectionState() {
    _cancelStreamTimer();
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _needsDetailResync = false;
    _conversationId = null;
    _rootId = null;
    _cursor = null;
    _session = null;
    _steps = const [];
    _activeStream = null;
    _hasSyncedOnce = false;
    _errorMessage = null;
    _resetReason = null;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _tombstoneStepIds.clear();
    _appliedCursorOrder.clear();
    _appliedCursors.clear();
    _clearStreamTracking();
  }

  void _clearStreamTracking() {
    _cancelStreamTimer();
    _pendingStreamEvent = null;
    _lastStreamSeqByTurn.clear();
    _turnSeqOrder.clear();
    _endedTurnIds.clear();
    _endedTurnOrder.clear();
  }

  void _cancelStreamTimer() {
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
  }

  void _emitUnwatch() {
    if (_watchTransport != null) {
      _watchTransport.unwatchPeerConversation();
    } else {
      _gateway.emit('bridge:unwatch');
    }
  }

  void _unwatchActivePeerRoom() {
    if (!_watchRequested) return;
    _watchRequested = false;
    _emitUnwatch();
  }

  void _handleDisconnected({bool socketLost = false, bool peerLost = false}) {
    final wasSocketLive = _isSocketLive;
    final wasPeerConnected = _isPeerConnected;
    // Emit `bridge:unwatch` trước khi đóng trạng thái (khi cầu nối rớt mà socket chính còn sống,
    // hoặc khi caller báo sắp ngắt kết nối).
    _unwatchActivePeerRoom();
    if (socketLost) _isSocketLive = false;
    if (peerLost) _isPeerConnected = false;

    _syncAttemptSeq++;
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _cancelStreamTimer();
    _pendingStreamEvent = null;

    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) {
      if (wasSocketLive != _isSocketLive ||
          wasPeerConnected != _isPeerConnected) {
        _publishState();
      }
      return;
    }

    _needsResyncOnConnect = true;
    // Giữ nguyên steps, session và cursor đã áp dụng; chỉ khóa giao diện.
    _phase = ConversationSyncPhase.disconnected;
    _errorMessage = null;
    _publishState();
  }

  void _handleConnectionReady({bool? socketLive, bool? peerConnected}) {
    final wasSocketLive = _isSocketLive;
    final wasCanConnect = _canConnect;
    if (socketLive != null) _isSocketLive = socketLive;
    if (peerConnected != null) _isPeerConnected = peerConnected;

    if (!_canConnect) {
      if (wasSocketLive != _isSocketLive) _publishState();
      return;
    }

    if (!_hasActiveSelection || _phase == ConversationSyncPhase.closed) {
      if (wasSocketLive != _isSocketLive || !wasCanConnect) _publishState();
      return;
    }

    final shouldSync =
        !wasCanConnect ||
        _needsResyncOnConnect ||
        _phase == ConversationSyncPhase.disconnected ||
        _phase == ConversationSyncPhase.loading;
    if (!shouldSync || _syncInFlight) {
      if (wasSocketLive != _isSocketLive) _publishState();
      return;
    }

    _needsResyncOnConnect = false;
    _phase = _hasSyncedOnce
        ? ConversationSyncPhase.resyncing
        : ConversationSyncPhase.loading;
    _errorMessage = null;
    _syncInFlight = true;
    _publishState();

    unawaited(
      _runWatchSync(
        seq: _selectionSeq,
        attemptSeq: ++_syncAttemptSeq,
        fetchDetail: !_hasSyncedOnce || _needsDetailResync,
      ),
    );
  }

  void _onSocketConnectEvent() {
    if (_disposed) return;
    if (!_isSocketLive) {
      _handleConnectionReady(socketLive: true);
      return;
    }
    if (!_canConnect ||
        !_hasActiveSelection ||
        _phase == ConversationSyncPhase.closed ||
        _syncInFlight) {
      return;
    }
    if (_needsResyncOnConnect || _phase == ConversationSyncPhase.disconnected) {
      _handleConnectionReady(socketLive: true);
    }
  }

  Future<void> _runWatchSync({
    required int seq,
    required int attemptSeq,
    required bool fetchDetail,
  }) async {
    _syncInFlight = true;
    final targetId = _conversationId;
    if (targetId == null || targetId.isEmpty) {
      _syncInFlight = false;
      return;
    }

    _isBuffering = true;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();

    _watchRequested = true;
    final ack = await _requestWatch(targetId, cursor: _cursor);
    if (_isStale(seq, attemptSeq)) {
      if (ack != null &&
          ack.ok &&
          !_watchRequested &&
          _isSocketLive &&
          !_disposed) {
        _emitUnwatch();
      }
      return;
    }

    if (ack == null) {
      _watchRequested = false;
      _failSync('Không đồng bộ được hội thoại máy phụ (hết thời gian chờ)');
      return;
    }

    if (!ack.ok) {
      _watchRequested = false;
      if (_isClosedError(ack.errorCode, ack.error)) {
        _closeSubscription(ack.error);
        return;
      }
      _failSync(
        ack.error.isNotEmpty
            ? ack.error
            : 'Không thể theo dõi hội thoại máy phụ',
      );
      return;
    }

    final resolvedId = ack.conversationId.isNotEmpty
        ? ack.conversationId
        : targetId;
    _rootId = resolvedId;
    _filterBuffersForPeer(resolvedId);

    var mustFetchDetail = fetchDetail || _resyncRequestedWhileBuffering;
    if (!mustFetchDetail) {
      final drainResult = _drainBufferedUpdates();
      if (drainResult != _DrainOutcome.clean) {
        mustFetchDetail = true;
      }
    }

    if (mustFetchDetail) {
      final loaded = await _fetchAndCommitPeerDetail(
        targetId: resolvedId,
        seq: seq,
        attemptSeq: attemptSeq,
      );
      if (_isStale(seq, attemptSeq)) return;
      if (!loaded) return;

      final postDrain = _drainBufferedUpdates();
      if (postDrain != _DrainOutcome.clean) {
        final retryLoaded = await _fetchAndCommitPeerDetail(
          targetId: resolvedId,
          seq: seq,
          attemptSeq: attemptSeq,
        );
        if (_isStale(seq, attemptSeq)) return;
        if (!retryLoaded) return;
        _bufferedUpdates.clear();
      }
    }

    if (ack.throughCursor.isNotEmpty && _cursor == null) {
      _setCursor(ack.throughCursor);
    }

    _isBuffering = false;
    _syncInFlight = false;
    _needsDetailResync = false;
    _hasSyncedOnce = true;
    _errorMessage = null;
    _phase = ConversationSyncPhase.synced;
    _drainBufferedStreams();
    _publishState();
  }

  /// Đồng bộ lại chi tiết khi nhận `bridge:conversation:resync` hoặc phát hiện thiếu cursor (gap)
  /// trong khi vẫn đang ở trong room `bridge-peer:<id>`.
  Future<void> _runDetailResync({
    required int seq,
    required int attemptSeq,
  }) async {
    _syncInFlight = true;
    final targetId = _rootId ?? _conversationId;
    if (targetId == null || targetId.isEmpty) {
      _syncInFlight = false;
      return;
    }

    _isBuffering = true;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();

    final loaded = await _fetchAndCommitPeerDetail(
      targetId: targetId,
      seq: seq,
      attemptSeq: attemptSeq,
    );
    if (_isStale(seq, attemptSeq)) return;
    if (!loaded) return;

    final postDrain = _drainBufferedUpdates();
    if (postDrain != _DrainOutcome.clean || _resyncRequestedWhileBuffering) {
      final retryLoaded = await _fetchAndCommitPeerDetail(
        targetId: targetId,
        seq: seq,
        attemptSeq: attemptSeq,
      );
      if (_isStale(seq, attemptSeq)) return;
      if (!retryLoaded) return;
      _bufferedUpdates.clear();
    }

    _isBuffering = false;
    _syncInFlight = false;
    _needsDetailResync = false;
    _hasSyncedOnce = true;
    _errorMessage = null;
    _phase = ConversationSyncPhase.synced;
    _drainBufferedStreams();
    _publishState();
  }

  Future<bool> _fetchAndCommitPeerDetail({
    required String targetId,
    required int seq,
    required int attemptSeq,
  }) async {
    // Mọi delta đến trước thời điểm gọi GET đã nằm trong dữ liệu GET; chỉ giữ các gói đến sau.
    _bufferedUpdates.clear();
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;

    Map<String, dynamic>? raw;
    try {
      raw = await _fetchPeerSession(address: _serverAddress, id: targetId);
    } catch (_) {
      raw = null;
    }
    if (_isStale(seq, attemptSeq)) return false;

    if (raw == null) {
      _needsDetailResync = true;
      _failSync('Không tải được hội thoại máy phụ');
      return false;
    }

    final parsed = ConversationSession.fromJson(asPeerSessionJson(raw));
    final nextSteps = List<AgentStep>.unmodifiable(parsed.steps);
    _steps = nextSteps;
    _session = _normalizePeerSessionMetadata(_session, parsed, nextSteps);
    _tombstoneStepIds.clear();
    // REST `/api/bridge/session` không kèm cursor: đặt lại để gói `bridge:conversation:update`
    // kế tiếp neo mốc cursor mới.
    _cursor = null;
    _appliedCursorOrder.clear();
    _appliedCursors.clear();
    _hasSyncedOnce = true;
    _needsDetailResync = false;
    _bumpRenderVersion();
    return true;
  }

  Future<BridgeWatchAck?> _requestWatch(
    String conversationId, {
    String? cursor,
  }) async {
    if (_watchTransport != null) {
      return _watchTransport.watchPeerConversation(
        conversationId,
        cursor: cursor,
        timeout: _ackTimeout,
      );
    }
    try {
      final payload = <String, dynamic>{
        'conversationId': conversationId,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      };
      final raw = await _gateway
          .emitWithAck('bridge:watch', payload)
          .timeout(_ackTimeout);
      final map = _extractJsonMap(raw);
      if (map == null) return null;
      return BridgeWatchAck.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  void _onUpdateRaw(dynamic raw) {
    final map = _extractJsonMap(raw);
    if (map == null) return;
    _onUpdateMap(map);
  }

  void _onUpdateMap(Map<String, dynamic> map) {
    if (_disposed ||
        _phase == ConversationSyncPhase.blank ||
        _phase == ConversationSyncPhase.closed) {
      return;
    }
    final event = ConversationUpdateEvent.fromJson(map);
    if (!_matchesPeerId(event.rootId)) return;

    if (_isBuffering || _syncInFlight) {
      if (_bufferedUpdates.length >= _maxBufferedUpdates) {
        _bufferOverflowed = true;
        return;
      }
      _bufferedUpdates.add(event);
      return;
    }

    if (_phase != ConversationSyncPhase.synced) return;

    if (event.resetRequired) {
      _cursor = null;
      _resetReason = event.reason.isNotEmpty ? event.reason : null;
      _triggerDetailResync();
      return;
    }

    if (_isDuplicateOrStaleUpdate(event)) return;

    // Lần delta đầu sau khi tải REST (chưa có cursor) hoặc nối tiếp đúng mốc cursor hiện tại.
    if (_cursor == null ||
        event.fromCursor.isEmpty ||
        event.fromCursor == _cursor) {
      _applyUpdateEvent(event);
      _publishState();
      return;
    }

    // Thiếu phiên bản (gap): giữ khóa, không nhảy cursor và đối soát lại chi tiết.
    _triggerDetailResync();
  }

  void _onStreamRaw(dynamic raw) {
    final map = _extractJsonMap(raw);
    if (map == null) return;
    _onStreamMap(map);
  }

  void _onStreamMap(Map<String, dynamic> map) {
    if (_disposed ||
        _phase == ConversationSyncPhase.blank ||
        _phase == ConversationSyncPhase.closed) {
      return;
    }
    final normalized = _normalizePeerStreamPayload(map);
    final event = ConversationStreamEvent.fromJson(normalized);
    if (!_matchesPeerId(event.rootId)) return;

    if (_isBuffering || _syncInFlight) {
      _bufferedStreams.add(event);
      return;
    }
    if (_phase != ConversationSyncPhase.synced) return;
    _handleStreamEvent(event);
  }

  void _onResyncRaw(dynamic raw) {
    final map = _extractJsonMap(raw);
    if (map == null) return;
    _onResyncNotice(BridgeConversationNotice.fromJson(map));
  }

  void _onResyncNotice(BridgeConversationNotice notice) {
    if (_disposed ||
        _phase == ConversationSyncPhase.blank ||
        _phase == ConversationSyncPhase.closed) {
      return;
    }
    if (!_matchesPeerId(notice.peerConversationId)) return;

    if (_isBuffering || _syncInFlight) {
      _resyncRequestedWhileBuffering = true;
      return;
    }
    if (_phase != ConversationSyncPhase.synced) return;
    _triggerDetailResync();
  }

  void _onGoneRaw(dynamic raw) {
    final map = _extractJsonMap(raw);
    if (map == null) return;
    _onGoneNotice(BridgeConversationNotice.fromJson(map));
  }

  void _onGoneNotice(BridgeConversationNotice notice) {
    if (_disposed ||
        _phase == ConversationSyncPhase.blank ||
        _phase == ConversationSyncPhase.closed) {
      return;
    }
    if (!_matchesPeerId(notice.peerConversationId)) return;
    _closeSubscription(
      notice.reason.isNotEmpty
          ? notice.reason
          : 'Hội thoại máy phụ không còn tồn tại hoặc không có quyền truy cập',
    );
  }

  void _triggerDetailResync() {
    _needsDetailResync = true;
    _phase = ConversationSyncPhase.resyncing;
    _errorMessage = null;
    _publishState();
    unawaited(
      _runDetailResync(seq: _selectionSeq, attemptSeq: ++_syncAttemptSeq),
    );
  }

  Map<String, dynamic> _normalizePeerStreamPayload(Map<String, dynamic> map) {
    final targetId = _rootId ?? _conversationId ?? '';
    final rawStream = map['stream'];
    if (rawStream is! Map) return map;
    final streamCopy = Map<String, dynamic>.from(rawStream);
    if ('${streamCopy['conversationId'] ?? ''}'.trim().isEmpty &&
        targetId.isNotEmpty) {
      streamCopy['conversationId'] = targetId;
    }
    final streamPath = '${streamCopy['projectPath'] ?? ''}';
    final mappedProjectPath = _session?.projectPath ?? '';
    if (streamPath.contains('/mounts/') &&
        mappedProjectPath.isNotEmpty &&
        !mappedProjectPath.contains('/mounts/')) {
      streamCopy['projectPath'] = mappedProjectPath;
    }
    final copy = Map<String, dynamic>.from(map);
    copy['stream'] = streamCopy;
    if ('${copy['rootId'] ?? ''}'.trim().isEmpty && targetId.isNotEmpty) {
      copy['rootId'] = targetId;
    }
    return copy;
  }

  bool _matchesPeerId(String id) {
    if (id.isEmpty) return _hasActiveSelection;
    return id == _conversationId || id == _rootId;
  }

  void _filterBuffersForPeer(String peerId) {
    _bufferedUpdates.removeWhere(
      (e) =>
          e.rootId.isNotEmpty &&
          e.rootId != peerId &&
          e.rootId != _conversationId,
    );
    _bufferedStreams.removeWhere(
      (e) =>
          e.rootId.isNotEmpty &&
          e.rootId != peerId &&
          e.rootId != _conversationId,
    );
  }

  void _handleStreamEvent(ConversationStreamEvent event) {
    final turnId = event.turnId;
    if (turnId.isNotEmpty) {
      if (_endedTurnIds.contains(turnId)) return;
      final lastSeq = _lastStreamSeqByTurn[turnId];
      if (lastSeq != null && event.streamSeq <= lastSeq) return;
      _recordTurnSeq(turnId, event.streamSeq);
    }

    final incoming = event.stream;
    final isTerminal = incoming == null || !incoming.isRunning;
    if (isTerminal && turnId.isNotEmpty) {
      _recordEndedTurn(turnId);
    }

    final isUrgent =
        isTerminal ||
        incoming.permissionRequest != null ||
        incoming.awaitingAnswer ||
        incoming.needsVerification ||
        incoming.error.isNotEmpty ||
        _streamFlushInterval <= Duration.zero;

    _pendingStreamEvent = event;
    if (isUrgent) {
      _flushPendingStream();
      return;
    }
    _streamFlushTimer ??= Timer(_streamFlushInterval, _flushPendingStream);
  }

  void _flushPendingStream() {
    _cancelStreamTimer();
    if (_disposed || _phase != ConversationSyncPhase.synced) {
      _pendingStreamEvent = null;
      return;
    }
    final event = _pendingStreamEvent;
    _pendingStreamEvent = null;
    if (event == null || !_matchesPeerId(event.rootId)) return;

    _activeStream = event.stream;
    _messageFlowEventSeq++;
    _bumpRenderVersion();
    _publishState();
  }

  void _drainBufferedStreams() {
    if (_bufferedStreams.isEmpty) return;
    final batch = List<ConversationStreamEvent>.of(_bufferedStreams);
    _bufferedStreams.clear();
    for (final event in batch) {
      if (!_matchesPeerId(event.rootId)) continue;
      final turnId = event.turnId;
      if (turnId.isNotEmpty) {
        if (_endedTurnIds.contains(turnId)) continue;
        final lastSeq = _lastStreamSeqByTurn[turnId];
        if (lastSeq != null && event.streamSeq <= lastSeq) continue;
        _recordTurnSeq(turnId, event.streamSeq);
      }
      final incoming = event.stream;
      if ((incoming == null || !incoming.isRunning) && turnId.isNotEmpty) {
        _recordEndedTurn(turnId);
      }
      _activeStream = incoming;
      _messageFlowEventSeq++;
      _bumpRenderVersion();
    }
  }

  _DrainOutcome _drainBufferedUpdates() {
    if (_bufferOverflowed) {
      _bufferedUpdates.clear();
      return _DrainOutcome.overflow;
    }

    for (final e in _bufferedUpdates) {
      if (e.resetRequired) {
        _resetReason = e.reason.isNotEmpty ? e.reason : _resetReason;
        _bufferedUpdates.clear();
        return _DrainOutcome.resetRequired;
      }
    }

    var progressed = true;
    while (progressed && _bufferedUpdates.isNotEmpty) {
      progressed = false;
      for (var i = 0; i < _bufferedUpdates.length; i++) {
        final event = _bufferedUpdates[i];
        if (_isDuplicateOrStaleUpdate(event)) {
          _bufferedUpdates.removeAt(i);
          progressed = true;
          break;
        }
        if (_cursor == null ||
            event.fromCursor.isEmpty ||
            event.fromCursor == _cursor) {
          _bufferedUpdates.removeAt(i);
          _applyUpdateEvent(event);
          progressed = true;
          break;
        }
      }
    }

    _bufferedUpdates.removeWhere(_isDuplicateOrStaleUpdate);
    if (_bufferedUpdates.isNotEmpty) {
      _bufferedUpdates.clear();
      return _DrainOutcome.gap;
    }
    return _DrainOutcome.clean;
  }

  void _applyUpdateEvent(ConversationUpdateEvent event) {
    for (final id in event.removedStepIds) {
      _tombstoneStepIds.add(id);
    }
    for (final step in event.upserts) {
      _tombstoneStepIds.remove(stepKey(step));
      if (step.stepId.isNotEmpty) _tombstoneStepIds.remove(step.stepId);
    }

    final updatedSteps = applyStepDelta(
      _steps,
      upserts: event.upserts,
      removedStepIds: event.removedStepIds,
    );
    _steps = List<AgentStep>.unmodifiable(updatedSteps);

    if (event.session != null) {
      _session = _normalizePeerSessionMetadata(
        _session,
        event.session!,
        _steps,
      );
    } else if (_session != null) {
      _session = _session!.copyWith(steps: _steps);
    }

    if (event.hasStream) {
      _activeStream = event.stream;
      if (event.stream == null || !event.stream!.isRunning) {
        _cancelStreamTimer();
        _pendingStreamEvent = null;
      }
    }

    if (event.toCursor.isNotEmpty) {
      _setCursor(event.toCursor);
    }
    _messageFlowEventSeq++;
    _bumpRenderVersion();
  }

  bool _isDuplicateOrStaleUpdate(ConversationUpdateEvent event) {
    final cur = _cursor;
    if (cur == null || cur.isEmpty) return false;
    if (event.toCursor.isNotEmpty && event.toCursor == cur) return true;
    if (event.toCursor.isNotEmpty && _appliedCursors.contains(event.toCursor)) {
      return true;
    }
    if (event.toCursor.isNotEmpty) {
      final cmp = _compareCursorVersions(event.toCursor, cur);
      if (cmp != null && cmp <= 0) return true;
    }
    return false;
  }

  void _setCursor(String cursor) {
    _cursor = cursor;
    if (_appliedCursors.add(cursor)) {
      _appliedCursorOrder.addLast(cursor);
      while (_appliedCursorOrder.length > _maxTrackedCursors) {
        final oldest = _appliedCursorOrder.removeFirst();
        _appliedCursors.remove(oldest);
      }
    }
  }

  void _recordTurnSeq(String turnId, int seq) {
    if (!_lastStreamSeqByTurn.containsKey(turnId)) {
      _turnSeqOrder.addLast(turnId);
      while (_turnSeqOrder.length > _maxTrackedTurns) {
        final oldest = _turnSeqOrder.removeFirst();
        _lastStreamSeqByTurn.remove(oldest);
      }
    }
    _lastStreamSeqByTurn[turnId] = seq;
  }

  void _recordEndedTurn(String turnId) {
    if (_endedTurnIds.add(turnId)) {
      _endedTurnOrder.addLast(turnId);
      while (_endedTurnOrder.length > _maxTrackedTurns) {
        final oldest = _endedTurnOrder.removeFirst();
        _endedTurnIds.remove(oldest);
      }
    }
  }

  void _failSync(String message) {
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _phase = _canConnect
        ? ConversationSyncPhase.error
        : ConversationSyncPhase.disconnected;
    _errorMessage = _canConnect ? message : null;
    _publishState();
  }

  void _closeSubscription(String message) {
    _unwatchActivePeerRoom();
    _syncAttemptSeq++;
    _syncInFlight = false;
    _isBuffering = false;
    _bufferOverflowed = false;
    _resyncRequestedWhileBuffering = false;
    _needsDetailResync = false;
    _bufferedUpdates.clear();
    _bufferedStreams.clear();
    _cancelStreamTimer();
    _pendingStreamEvent = null;
    _activeStream = null;
    _phase = ConversationSyncPhase.closed;
    _errorMessage = message.isNotEmpty
        ? message
        : 'Hội thoại máy phụ không còn tồn tại hoặc không có quyền truy cập';
    _bumpRenderVersion();
    _publishState();
  }

  bool _isStale(int seq, int attemptSeq) =>
      _disposed || seq != _selectionSeq || attemptSeq != _syncAttemptSeq;

  void _bumpRenderVersion() {
    _renderVersion++;
  }

  void _publishState() {
    if (_disposed) return;
    _state = ConversationSyncState(
      phase: _phase,
      isSocketLive: _isSocketLive,
      requestedConversationId: _conversationId,
      rootId: _rootId,
      cursor: _cursor,
      session: _session,
      steps: _steps,
      activeStream: _activeStream,
      hasSyncedOnce: _hasSyncedOnce,
      errorMessage: _errorMessage,
      resetReason: _resetReason,
      renderVersion: _renderVersion,
      selectionSeq: _selectionSeq,
      messageFlowEventSeq: _messageFlowEventSeq,
    );
    if (!_stateController.isClosed) {
      _stateController.add(_state);
    }
    notifyListeners();
  }
}

/// Chuẩn hóa metadata của conversation máy phụ (gắn tiền tố `peer:` cho model, làm sạch tiêu đề
/// và giữ nguyên `projectPath`/`projectName` đã ánh xạ về máy chính nếu gói máy phụ còn mang `/mounts/`).
ConversationSession _normalizePeerSessionMetadata(
  ConversationSession? existing,
  ConversationSession incoming,
  List<AgentStep> steps,
) {
  final rawModel = incoming.selectedModel.trim();
  final normalizedModel = rawModel.isEmpty
      ? ''
      : (isPeerModel(rawModel) ? rawModel : toPeerModelId(rawModel));
  final rawContextModel = incoming.contextModel.trim();
  final normalizedContextModel = rawContextModel.isEmpty
      ? ''
      : (isPeerModel(rawContextModel)
            ? rawContextModel
            : toPeerModelId(rawContextModel));

  final hasLocalProject =
      existing != null &&
      existing.projectPath.isNotEmpty &&
      !existing.projectPath.contains('/mounts/');
  final incomingIsMount =
      incoming.projectPath.isEmpty || incoming.projectPath.contains('/mounts/');
  final effectiveProjectPath = (incomingIsMount && hasLocalProject)
      ? existing.projectPath
      : incoming.projectPath;
  final effectiveProjectName = (incomingIsMount && hasLocalProject)
      ? existing.projectName
      : incoming.projectName;

  final normalized = incoming.copyWith(
    title: peerSessionTitle(title: incoming.title),
    selectedModel: normalizedModel,
    contextModel: normalizedContextModel,
    projectPath: effectiveProjectPath,
    projectName: effectiveProjectName,
  );
  return _mergeSessionMetadata(existing, normalized, steps);
}
