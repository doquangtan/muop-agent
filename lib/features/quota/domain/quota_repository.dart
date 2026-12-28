import 'dart:async';

import 'package:muop_agent/features/quota/domain/quota_entities.dart';

/// Interface (domain) của feature quota. Mỗi màn hình chỉ gọi endpoint của provider nó hiển thị.
abstract class QuotaRepository {
  /// Quota của cả hai provider (`GET /api/quota`). Trả về `null` khi không kết nối được server.
  Future<QuotaSnapshot?> fetchAll(String address);

  /// Quota một provider (`GET /api/quota/agy` hoặc `/api/quota/claude`).
  /// Trả về `null` khi không kết nối được server.
  Future<QuotaReport?> fetchProvider(String address, String provider);
}

/// Mở rộng [QuotaRepository] cho tài khoản sandbox (`accountId`), không phá các bản giả chỉ dùng Main.
abstract class QuotaAccountRepository extends QuotaRepository {
  /// Quota một provider của một tài khoản (`GET /api/quota/<provider>?accountId=<id>`);
  /// `accountId` rỗng là tài khoản chính Main. Trả `null` khi không kết nối được server.
  Future<QuotaReport?> fetchProviderForAccount(
    String address,
    String provider,
    String accountId,
  );

  /// Cập nhật quota của các tài khoản sandbox (`quotas:update` có `accountId`); bản chụp Main bị bỏ.
  Stream<QuotaAccountUpdate> get accountUpdates;
}
