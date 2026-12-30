import 'dart:async';
import 'dart:typed_data';

import 'package:muop_agent/features/asr/data/local_asr_model_store.dart';
import 'package:muop_agent/features/asr/data/local_asr_repository.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

/// Định tuyến TinyASR giữa chạy cục bộ ([LocalAsrRepository]) và máy chủ
/// ([AsrRepository] qua Socket.IO) theo [mode]. Tự về máy chủ khi thiết bị
/// không chạy được bản cục bộ (Web, thiếu thư viện native).
class HybridAsrRepository implements AsrRepository {
  HybridAsrRepository({
    required this._local,
    required this._remote,
    LocalAsrModelStore? store,
  }) : _store = store ?? LocalAsrModelStore() {
    _mode = defaultAsrExecutionMode(localSupported: isLocalSupported);
    unawaited(_restorePreferredMode());
  }

  final LocalAsrRepository _local;
  final AsrRepository _remote;
  final LocalAsrModelStore _store;

  final StreamController<AsrExecutionMode> _modes =
      StreamController<AsrExecutionMode>.broadcast();
  final StreamController<AsrStatus> _ownStatus =
      StreamController<AsrStatus>.broadcast();
  final Map<String, AsrRepository> _sessionOwners = <String, AsrRepository>{};

  late AsrExecutionMode _mode;
  bool _modeTouched = false;

  late final Stream<AsrStatus> _statusStream = _routed<AsrStatus>(
    () => _local.statusStream,
    () => _remote.statusStream,
    extra: _ownStatus.stream,
  );
  late final Stream<AsrPartialEvent> _partialStream = _routed<AsrPartialEvent>(
    () => _local.partialStream,
    () => _remote.partialStream,
  );
  late final Stream<AsrFinalEvent> _finalStream = _routed<AsrFinalEvent>(
    () => _local.finalStream,
    () => _remote.finalStream,
  );

  bool get isLocalSupported => _local.isLocalSupported;

  AsrExecutionMode get mode => _mode;

  Stream<AsrExecutionMode> get modeStream => _modes.stream;

  AsrRepository get _active =>
      _mode == AsrExecutionMode.local ? _local : _remote;

  Future<void> _restorePreferredMode() async {
    try {
      final saved = await _store.loadPreferredMode();
      if (_modeTouched || saved == null) return;
      _applyMode(saved);
    } catch (_) {
      // Giữ chế độ mặc định nếu không đọc được cấu hình.
    }
  }

  /// Áp chế độ (đã ép về `server` nếu không hỗ trợ local). Trả `true` nếu đổi.
  bool _applyMode(AsrExecutionMode wanted) {
    final next = (wanted == AsrExecutionMode.local && !isLocalSupported)
        ? AsrExecutionMode.server
        : wanted;
    if (next == _mode) return false;
    _mode = next;
    if (!_modes.isClosed) _modes.add(next);
    return true;
  }

  Future<void> setMode(
    AsrExecutionMode next, {
    String serverAddress = '',
  }) async {
    _modeTouched = true;
    _applyMode(next);
    try {
      await _store.savePreferredMode(_mode);
    } catch (_) {
      // Không lưu được vẫn dùng chế độ trong phiên chạy này.
    }
    // Đối soát trạng thái thật của nguồn mới rồi phát lên statusStream.
    final status = await _active.fetchStatus(serverAddress);
    if (status != null && !_ownStatus.isClosed) _ownStatus.add(status);
  }

  /// Phát sự kiện của nguồn đang chọn, bỏ sự kiện của nguồn còn lại.
  Stream<T> _routed<T>(
    Stream<T> Function() local,
    Stream<T> Function() remote, {
    Stream<T>? extra,
  }) {
    late final StreamController<T> controller;
    final subs = <StreamSubscription<T>>[];
    controller = StreamController<T>.broadcast(
      onListen: () {
        subs
          ..add(
            local().where((_) => _mode == AsrExecutionMode.local).listen(
              controller.add,
              onError: controller.addError,
            ),
          )
          ..add(
            remote().where((_) => _mode == AsrExecutionMode.server).listen(
              controller.add,
              onError: controller.addError,
            ),
          );
        if (extra != null) subs.add(extra.listen(controller.add));
      },
      onCancel: () async {
        for (final sub in subs) {
          await sub.cancel();
        }
        subs.clear();
      },
    );
    return controller.stream;
  }

  @override
  Stream<AsrStatus> get statusStream => _statusStream;

  @override
  Stream<AsrPartialEvent> get partialStream => _partialStream;

  @override
  Stream<AsrFinalEvent> get finalStream => _finalStream;

  @override
  Future<AsrStatus?> fetchStatus(String serverAddress) =>
      _active.fetchStatus(serverAddress);

  @override
  Future<({bool ok, String error, AsrStatus? status})> downloadModel(
    String serverAddress, {
    String? language,
  }) => _active.downloadModel(serverAddress, language: language);

  @override
  Future<({bool ok, String error, AsrStatus? status})> setLanguage(
    String serverAddress,
    String language,
  ) => _active.setLanguage(serverAddress, language);

  @override
  Future<AsrStartResult> startSession({String? language}) async {
    var repo = _active;
    var result = await repo.startSession(language: language);
    if (!result.ok &&
        identical(repo, _local) &&
        result.errorCode == 'native_unavailable') {
      // Thiết bị không chạy được bản cục bộ: về máy chủ (không ghi đè cấu hình đã lưu).
      _applyMode(AsrExecutionMode.server);
      repo = _remote;
      result = await repo.startSession(language: language);
    }
    if (result.ok && result.sessionId.isNotEmpty) {
      _sessionOwners[result.sessionId] = repo;
    }
    return result;
  }

  AsrRepository _ownerOf(String sessionId) =>
      _sessionOwners[sessionId] ?? _active;

  @override
  void sendAudioChunk(String sessionId, Uint8List pcm16Bytes) =>
      _ownerOf(sessionId).sendAudioChunk(sessionId, pcm16Bytes);

  @override
  Future<AsrStopResult> stopSession(String sessionId) async {
    final owner = _ownerOf(sessionId);
    try {
      return await owner.stopSession(sessionId);
    } finally {
      _sessionOwners.remove(sessionId);
    }
  }

  @override
  void cancelSession(String sessionId) {
    _ownerOf(sessionId).cancelSession(sessionId);
    _sessionOwners.remove(sessionId);
  }
}
