import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';
import 'package:muop_agent/features/asr/domain/voice_recorder.dart';

/// Điều phối vòng đời nhập liệu bằng giọng nói (TinyASR) gắn trực tiếp với ô nhập chat.
///
/// Tuân thủ nguyên tắc UI/UX:
/// - Phản hồi ngay trong khung hình đầu ([VoiceInputPhase.starting] / [VoiceInputPhase.finalizing]).
/// - Trạng thái dữ liệu mô hình chỉ đổi khi máy chủ xác nhận (`GET /api/asr/status` + `asr:status`).
/// - Lỗi và timeout tự tắt trạng thái bận, hiện thông báo tiếng Việt rõ ràng, không làm mất chữ đã nhận.
class VoiceComposerController extends ChangeNotifier {
  VoiceComposerController({
    required this._repository,
    required this._recorder,
    required this._textController,
    required this._serverAddressProvider,
    this._onFocusInput,
  }) {
    _statusSub = _repository.statusStream.listen(_handleStatusEvent);
    _partialSub = _repository.partialStream.listen(_handlePartialEvent);
  }

  final AsrRepository _repository;
  final VoiceAudioRecorder _recorder;
  final TextEditingController _textController;
  final String Function() _serverAddressProvider;
  final VoidCallback? _onFocusInput;

  StreamSubscription<AsrStatus>? _statusSub;
  StreamSubscription<AsrPartialEvent>? _partialSub;
  StreamSubscription<Uint8List>? _audioSub;
  Timer? _elapsedTimer;

  VoiceInputPhase _phase = VoiceInputPhase.idle;
  AsrStatus? _status;
  String _activeSessionId = '';
  String _activeLanguageLabel = 'Tiếng Việt';
  double _audioLevel = 0.0;
  int _elapsedSeconds = 0;
  bool _needsModelDownload = false;
  bool _downloadRequestBusy = false;
  String _errorMessage = '';
  int _runToken = 0;
  bool _disposed = false;

  // Vùng văn bản gốc trước khi bắt đầu đọc, để chèn đúng tại con trỏ và khôi phục khi Hủy.
  TextEditingValue? _beforeValue;
  String _prefix = '';
  String _suffix = '';
  String _leadingSpace = '';
  String _trailingSpace = '';
  String _lastTranscript = '';

  VoiceInputPhase get phase => _phase;
  AsrStatus? get status => _status;
  double get audioLevel => _audioLevel;
  int get elapsedSeconds => _elapsedSeconds;
  String get activeLanguageLabel =>
      _status?.languageLabel.isNotEmpty == true
          ? _status!.languageLabel
          : _activeLanguageLabel;
  bool get isBusy => _phase != VoiceInputPhase.idle;
  bool get isRecording => _phase == VoiceInputPhase.recording;
  bool get isDownloading => _downloadRequestBusy || (_status?.downloading ?? false);
  bool get needsModelDownload => _needsModelDownload && !isDownloading && !(_status?.ready ?? false);
  String get errorMessage => _errorMessage;

  /// Có nội dung cần hiển thị trên thanh trạng thái giọng nói phía trên ô nhập.
  bool get hasBanner =>
      _phase != VoiceInputPhase.idle ||
      needsModelDownload ||
      isDownloading ||
      _errorMessage.isNotEmpty;

  String get elapsedLabel {
    final mins = _elapsedSeconds ~/ 60;
    final secs = _elapsedSeconds % 60;
    return '${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  Future<void> refreshStatus() async {
    final addr = _serverAddressProvider();
    if (addr.trim().isEmpty) return;
    final fetched = await _repository.fetchStatus(addr);
    if (_disposed || fetched == null) return;
    _applyServerStatus(fetched);
  }

  void dismissBanner() {
    if (_phase != VoiceInputPhase.idle || isDownloading) return;
    if (!_needsModelDownload && _errorMessage.isEmpty) return;
    _needsModelDownload = false;
    _errorMessage = '';
    _notify();
  }

  Future<void> toggleRecording() async {
    switch (_phase) {
      case VoiceInputPhase.idle:
        await startRecording();
      case VoiceInputPhase.recording:
        await stopAndCommit();
      case VoiceInputPhase.starting:
      case VoiceInputPhase.finalizing:
        // Đang chuyển trạng thái: chống bấm đúp (quy tắc UI 6).
        return;
    }
  }

  Future<void> startRecording() async {
    if (_phase != VoiceInputPhase.idle || _disposed) return;

    final token = ++_runToken;
    _errorMessage = '';
    _needsModelDownload = false;
    _audioLevel = 0.0;
    _elapsedSeconds = 0;
    _lastTranscript = '';
    _phase = VoiceInputPhase.starting;
    _notify();

    // Lưu vị trí con trỏ / vùng chọn hiện tại để chèn văn bản ngay tại chỗ.
    _captureAnchor();

    final startRes = await _repository.startSession();
    if (_disposed || token != _runToken) {
      if (startRes.ok && startRes.sessionId.isNotEmpty) {
        _repository.cancelSession(startRes.sessionId);
      }
      return;
    }

    if (startRes.status != null) {
      _status = startRes.status;
    }

    if (!startRes.ok || startRes.sessionId.isEmpty) {
      _phase = VoiceInputPhase.idle;
      if (startRes.errorCode == 'model_not_installed') {
        _needsModelDownload = true;
        _errorMessage = '';
      } else if (startRes.errorCode == 'model_downloading') {
        _needsModelDownload = false;
        _errorMessage = '';
      } else {
        _errorMessage = startRes.error.isNotEmpty
            ? startRes.error
            : 'Không khởi động được nhận dạng giọng nói TinyASR.';
      }
      _notify();
      unawaited(refreshStatus());
      return;
    }

    _activeSessionId = startRes.sessionId;
    if (startRes.language.isNotEmpty) {
      _activeLanguageLabel = _labelForCode(startRes.language);
    }

    try {
      final pcmStream = await _recorder.start(
        sampleRate: startRes.sampleRate > 0 ? startRes.sampleRate : 16000,
        channels: 1,
      );
      if (_disposed || token != _runToken) {
        await _recorder.stop();
        _repository.cancelSession(startRes.sessionId);
        return;
      }

      _audioSub = pcmStream.listen(
        (chunk) {
          if (_disposed || token != _runToken || _phase != VoiceInputPhase.recording) {
            return;
          }
          _repository.sendAudioChunk(_activeSessionId, chunk);
          final lvl = computePcm16Level(chunk);
          // Làm mượt nhẹ mức âm lượng để vạch sóng không giật gắt.
          _audioLevel = (_audioLevel * 0.45 + lvl * 0.55).clamp(0.0, 1.0);
          _notify();
        },
        onError: (Object error) {
          if (_disposed || token != _runToken) return;
          unawaited(_handleCaptureError('Lỗi thu âm micro: ${_cleanError(error)}'));
        },
      );

      _elapsedTimer?.cancel();
      _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (_disposed || token != _runToken || _phase != VoiceInputPhase.recording) {
          return;
        }
        _elapsedSeconds++;
        _notify();
      });

      _phase = VoiceInputPhase.recording;
      _notify();
    } catch (e) {
      _repository.cancelSession(startRes.sessionId);
      _activeSessionId = '';
      await _cleanupRecorderOnly();
      if (_disposed || token != _runToken) return;
      _phase = VoiceInputPhase.idle;
      _errorMessage = _cleanError(e);
      _notify();
    }
  }

  /// Dừng micro, chờ TinyASR chạy lượt giải mã đầy đủ ngữ cảnh và chốt văn bản vào ô nhập.
  Future<void> stopAndCommit() async {
    if (_phase != VoiceInputPhase.recording || _disposed) return;

    final token = ++_runToken;
    final sessionId = _activeSessionId;
    _activeSessionId = '';
    _phase = VoiceInputPhase.finalizing;
    _audioLevel = 0.0;
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _notify();

    await _cleanupRecorderOnly();
    final stopRes = await _repository.stopSession(sessionId);
    if (_disposed || token != _runToken) return;

    if (stopRes.ok) {
      final finalText = stopRes.text.trim().isNotEmpty
          ? stopRes.text.trim()
          : _lastTranscript.trim();
      if (finalText.isNotEmpty) {
        _applyTranscriptToField(finalText);
      } else {
        _restoreBeforeValue();
      }
      _errorMessage = '';
    } else {
      // Giữ lại phần chữ đã nhận live nếu có, đồng thời báo lỗi rõ ràng.
      if (_lastTranscript.trim().isEmpty) {
        _restoreBeforeValue();
      }
      _errorMessage = stopRes.error.isNotEmpty
          ? stopRes.error
          : 'Không hoàn tất được nhận dạng giọng nói.';
    }

    _phase = VoiceInputPhase.idle;
    _clearAnchor();
    _notify();
    _onFocusInput?.call();
  }

  /// Hủy phiên ghi âm hiện tại và khôi phục nguyên trạng nội dung ô nhập trước khi bấm micro.
  Future<void> cancelRecording({bool restoreText = true}) async {
    if (_phase == VoiceInputPhase.idle) return;
    _runToken++;
    final sid = _activeSessionId;
    _activeSessionId = '';
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _audioLevel = 0.0;
    _phase = VoiceInputPhase.idle;
    if (sid.isNotEmpty) {
      _repository.cancelSession(sid);
    }
    if (restoreText) {
      _restoreBeforeValue();
    }
    _clearAnchor();
    _notify();
    await _cleanupRecorderOnly();
  }

  /// Bắt đầu tải mô hình TinyASR trên máy chủ (có phản hồi ngay trước khi server trả lời).
  Future<void> downloadModel({String? language}) async {
    if (_downloadRequestBusy || _disposed) return;
    final addr = _serverAddressProvider();
    if (addr.trim().isEmpty) {
      _errorMessage = 'Chưa có địa chỉ máy chủ để tải mô hình TinyASR.';
      _notify();
      return;
    }
    _downloadRequestBusy = true;
    _errorMessage = '';
    _needsModelDownload = false;
    _notify();

    final res = await _repository.downloadModel(addr, language: language);
    if (_disposed) return;
    _downloadRequestBusy = false;
    if (res.status != null) {
      _applyServerStatus(res.status!);
    }
    if (!res.ok && res.error.isNotEmpty) {
      _errorMessage = res.error;
    }
    _notify();
    // Đối soát trạng thái thật từ máy chủ sau thao tác (quy tắc UI 4).
    unawaited(refreshStatus());
  }

  Future<void> _handleCaptureError(String message) async {
    final sid = _activeSessionId;
    _activeSessionId = '';
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _audioLevel = 0.0;
    _phase = VoiceInputPhase.idle;
    if (sid.isNotEmpty) {
      _repository.cancelSession(sid);
    }
    await _cleanupRecorderOnly();
    if (_disposed) return;
    _errorMessage = message;
    _clearAnchor();
    _notify();
  }

  void _handleStatusEvent(AsrStatus status) {
    if (_disposed) return;
    _applyServerStatus(status);
  }

  void _applyServerStatus(AsrStatus next) {
    final wasDownloading = _status?.downloading ?? false;
    _status = next;
    if (next.ready) {
      _needsModelDownload = false;
      if (wasDownloading) {
        _errorMessage = '';
      }
    }
    if (!next.downloading && next.error.isNotEmpty) {
      _errorMessage = next.error;
    }
    _notify();
  }

  void _handlePartialEvent(AsrPartialEvent event) {
    if (_disposed ||
        _phase != VoiceInputPhase.recording ||
        event.sessionId != _activeSessionId) {
      return;
    }
    final text = event.text.trim();
    if (text.isEmpty || text == _lastTranscript) return;
    _lastTranscript = text;
    _applyTranscriptToField(text);
  }

  void _captureAnchor() {
    final value = _textController.value;
    _beforeValue = value;
    final text = value.text;
    final sel = value.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    _prefix = text.substring(0, start);
    _suffix = text.substring(end);
    _leadingSpace =
        _prefix.isNotEmpty && !RegExp(r'\s$').hasMatch(_prefix) ? ' ' : '';
    _trailingSpace =
        _suffix.isNotEmpty && !RegExp(r'^\s').hasMatch(_suffix) ? ' ' : '';
  }

  void _applyTranscriptToField(String transcript) {
    final inserted = '$_leadingSpace$transcript$_trailingSpace';
    final nextText = '$_prefix$inserted$_suffix';
    final caret = _prefix.length + _leadingSpace.length + transcript.length;
    _textController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: caret),
    );
  }

  void _restoreBeforeValue() {
    final before = _beforeValue;
    if (before != null) {
      _textController.value = before;
    }
  }

  void _clearAnchor() {
    _beforeValue = null;
    _prefix = '';
    _suffix = '';
    _leadingSpace = '';
    _trailingSpace = '';
    _lastTranscript = '';
  }

  String _labelForCode(String code) {
    final models = _status?.models ?? const <AsrModelInfo>[];
    for (final m in models) {
      if (m.code == code) return m.label;
    }
    return switch (code) {
      'vi' => 'Tiếng Việt',
      'en' => 'Tiếng Anh',
      'ja' => 'Tiếng Nhật',
      'ko' => 'Tiếng Hàn',
      'zh' => 'Tiếng Trung',
      'fr' => 'Tiếng Pháp',
      'de' => 'Tiếng Đức',
      'ru' => 'Tiếng Nga',
      _ => code.toUpperCase(),
    };
  }

  static String _cleanError(Object error) {
    final raw = error.toString().trim();
    if (raw.startsWith('Exception: ')) {
      return raw.substring('Exception: '.length).trim();
    }
    return raw;
  }

  Future<void> _cleanupRecorderOnly() async {
    final sub = _audioSub;
    _audioSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    try {
      await _recorder.stop();
    } catch (_) {}
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _runToken++;
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    if (_activeSessionId.isNotEmpty) {
      _repository.cancelSession(_activeSessionId);
      _activeSessionId = '';
    }
    unawaited(_statusSub?.cancel());
    unawaited(_partialSub?.cancel());
    unawaited(_audioSub?.cancel());
    unawaited(_recorder.dispose());
    super.dispose();
  }
}
