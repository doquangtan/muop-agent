import 'package:muop_agent/features/sftp/domain/sftp_entities.dart';
import 'package:muop_agent/features/sftp/domain/sftp_repository.dart';

/// Phiên SFTP của "Máy này" dùng chung cho mọi tính năng file của app (duyệt thư mục,
/// tải xuống từ khung chat, cây project). Mở một lần cho mỗi server; phiên mất thì mở lại.
class LocalSftp {
  LocalSftp(this.repo);

  final SftpRepository repo;
  final Map<String, String> _sessions = {};
  final Map<String, Future<SftpReply>> _opening = {};

  /// Chạy [op] trên phiên của máy này. Phiên đã kết thúc trên server thì mở lại và chạy lại một lần.
  Future<SftpReply> run(
    String address,
    Future<SftpReply> Function(String sessionId) op,
  ) async {
    final sid = await _sessionId(address);
    if (sid.id == null) return sid.failure!;
    final reply = await op(sid.id!);
    if (!reply.sessionGone) return reply;
    if (_sessions[address] == sid.id) _sessions.remove(address);
    final reopened = await _sessionId(address);
    return reopened.id == null ? reopened.failure! : op(reopened.id!);
  }

  Future<({String? id, SftpReply? failure})> _sessionId(String address) async {
    final current = _sessions[address];
    if (current != null) return (id: current, failure: null);

    final pending = _opening.putIfAbsent(
      address,
      () => repo.openLocal(address),
    );
    try {
      final reply = await pending;
      final id = reply.ok ? reply.session?.sessionId : null;
      if (id != null && identical(_opening[address], pending)) {
        _sessions[address] = id;
      }
      return (id: id, failure: id == null ? reply : null);
    } finally {
      if (identical(_opening[address], pending)) _opening.remove(address);
    }
  }

  /// Quên phiên đã lưu của server (khi đổi địa chỉ hoặc đăng xuất).
  void forget(String address) {
    _sessions.remove(address);
    _opening.remove(address);
  }
}
