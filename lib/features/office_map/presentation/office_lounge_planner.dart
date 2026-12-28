import 'package:muop_agent/features/office_map/domain/office_models.dart';
import 'package:muop_agent/features/office_map/presentation/office_layout.dart';

/// Kết quả phân công hoạt động và vị trí cho một cư dân trong phòng giải trí.
class LoungeAssignment {
  const LoungeAssignment({required this.action, required this.spot});

  final OfficeLoungeAction action;
  final OfficeLoungeSpot spot;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LoungeAssignment && other.action == action && other.spot == spot;

  @override
  int get hashCode => Object.hash(action, spot);

  @override
  String toString() => 'LoungeAssignment(action: $action, spot: ${spot.id})';
}

/// Băm FNV-1a 32-bit xác định dùng cho phân công và lệch thời điểm trong phòng
/// giải trí.
int loungeFnv1a32(String input) {
  var hash = 0x811c9dc5;
  for (var i = 0; i < input.length; i++) {
    hash ^= input.codeUnitAt(i);
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// Độ trễ khởi hành xác định trong khoảng `0..3000` ms cho mỗi cư dân khi sang
/// chu kỳ mới để tránh cả phòng đi lại đồng loạt.
int loungeStaggerDelayMs(String residentId, int epoch) =>
    loungeFnv1a32('delay:$residentId:$epoch') % 3001;

/// Phân công hoạt động và điểm đứng/ngồi xác định cho cư dân phòng giải trí.
///
/// [residentIds] cần được sắp trước theo `deskSlot`. Cùng đầu vào luôn cho cùng
/// kết quả, mỗi [OfficeLoungeSpot] có tối đa một người, và mọi nhóm trò chuyện
/// có `group >= 0` luôn được ghép theo cặp 2 người.
Map<String, LoungeAssignment> planLounge({
  required List<String> residentIds,
  required int epoch,
  required List<OfficeLoungeSpot> spots,
}) {
  if (residentIds.isEmpty || spots.isEmpty) {
    return const <String, LoungeAssignment>{};
  }

  final orderedIds = <String>[];
  final seenIds = <String>{};
  for (final id in residentIds) {
    if (seenIds.add(id)) {
      orderedIds.add(id);
    }
  }

  final sortedSpots = List<OfficeLoungeSpot>.of(spots)
    ..sort((a, b) => a.id.compareTo(b.id));

  final coffeeSpots = <OfficeLoungeSpot>[];
  final movieSpots = <OfficeLoungeSpot>[];
  final soloChatSpots = <OfficeLoungeSpot>[];
  final chatGroupMap = <int, List<OfficeLoungeSpot>>{};

  for (final spot in sortedSpots) {
    switch (spot.action) {
      case OfficeLoungeAction.coffee:
        coffeeSpots.add(spot);
      case OfficeLoungeAction.movie:
        movieSpots.add(spot);
      case OfficeLoungeAction.chat:
        if (spot.group >= 0) {
          (chatGroupMap[spot.group] ??= <OfficeLoungeSpot>[]).add(spot);
        } else {
          soloChatSpots.add(spot);
        }
    }
  }

  final chatGroups =
      chatGroupMap.entries.where((entry) => entry.value.length >= 2).toList()
        ..sort((a, b) => a.value.first.id.compareTo(b.value.first.id));

  final preferred = <String, OfficeLoungeAction>{
    for (final id in orderedIds)
      id: OfficeLoungeAction.values[loungeFnv1a32('$id:$epoch') % 3],
  };

  final assignments = <String, LoungeAssignment>{};
  final usedSpotIds = <int>{};
  final usedChatGroups = <int>{};
  final overflow = <String>[];

  OfficeLoungeSpot? takeFirstFree(List<OfficeLoungeSpot> candidates) {
    for (final spot in candidates) {
      if (usedSpotIds.add(spot.id)) return spot;
    }
    return null;
  }

  (OfficeLoungeSpot, OfficeLoungeSpot)? takeFreeChatGroup() {
    for (final entry in chatGroups) {
      if (usedChatGroups.contains(entry.key)) continue;
      final available = [
        for (final spot in entry.value)
          if (!usedSpotIds.contains(spot.id)) spot,
      ];
      if (available.length < 2) continue;
      usedChatGroups.add(entry.key);
      usedSpotIds.add(available[0].id);
      usedSpotIds.add(available[1].id);
      return (available[0], available[1]);
    }
    return null;
  }

  bool tryAssignCoffee(String id) {
    final spot = takeFirstFree(coffeeSpots);
    if (spot == null) return false;
    assignments[id] = LoungeAssignment(
      action: OfficeLoungeAction.coffee,
      spot: spot,
    );
    return true;
  }

  bool tryAssignMovie(String id) {
    final spot = takeFirstFree(movieSpots);
    if (spot == null) return false;
    assignments[id] = LoungeAssignment(
      action: OfficeLoungeAction.movie,
      spot: spot,
    );
    return true;
  }

  bool tryAssignChatPair(String id, int startIndex) {
    String? partnerId;
    for (var j = startIndex + 1; j < orderedIds.length; j++) {
      final candidate = orderedIds[j];
      if (assignments.containsKey(candidate)) continue;
      if (preferred[candidate] == OfficeLoungeAction.chat) {
        partnerId = candidate;
        break;
      }
    }
    if (partnerId == null) return false;
    final pair = takeFreeChatGroup();
    if (pair == null) return false;
    assignments[id] = LoungeAssignment(
      action: OfficeLoungeAction.chat,
      spot: pair.$1,
    );
    assignments[partnerId] = LoungeAssignment(
      action: OfficeLoungeAction.chat,
      spot: pair.$2,
    );
    return true;
  }

  for (var i = 0; i < orderedIds.length; i++) {
    final id = orderedIds[i];
    if (assignments.containsKey(id)) continue;

    final assigned = switch (preferred[id]!) {
      OfficeLoungeAction.coffee =>
        tryAssignCoffee(id) || tryAssignMovie(id) || tryAssignChatPair(id, i),
      OfficeLoungeAction.movie =>
        tryAssignMovie(id) || tryAssignChatPair(id, i) || tryAssignCoffee(id),
      OfficeLoungeAction.chat =>
        tryAssignChatPair(id, i) || tryAssignCoffee(id) || tryAssignMovie(id),
    };

    if (!assigned) {
      overflow.add(id);
    }
  }

  // Hàng dự phòng khi cà phê và xem phim đều hết chỗ: ghép cặp vào nhóm chat
  // còn trống trước, phần lẻ mới dùng điểm chat dự phòng (group == -1).
  var idx = 0;
  while (idx + 1 < overflow.length) {
    final pair = takeFreeChatGroup();
    if (pair == null) break;
    assignments[overflow[idx]] = LoungeAssignment(
      action: OfficeLoungeAction.chat,
      spot: pair.$1,
    );
    assignments[overflow[idx + 1]] = LoungeAssignment(
      action: OfficeLoungeAction.chat,
      spot: pair.$2,
    );
    idx += 2;
  }

  for (; idx < overflow.length; idx++) {
    final id = overflow[idx];
    final soloSpot = takeFirstFree(soloChatSpots);
    if (soloSpot != null) {
      assignments[id] = LoungeAssignment(
        action: OfficeLoungeAction.chat,
        spot: soloSpot,
      );
      continue;
    }
    final anySpot = takeFirstFree(sortedSpots);
    if (anySpot != null) {
      assignments[id] = LoungeAssignment(action: anySpot.action, spot: anySpot);
    }
  }

  return assignments;
}

/// Kết quả phân công hoạt động nghỉ ngơi kiểu NPC cho trưởng phòng.
class ManagerIdleAssignment {
  const ManagerIdleAssignment({required this.action, required this.spot});

  final OfficeManagerIdleAction action;
  final OfficeManagerIdleSpot spot;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ManagerIdleAssignment &&
          other.action == action &&
          other.spot == spot;

  @override
  int get hashCode => Object.hash(action, spot);

  @override
  String toString() =>
      'ManagerIdleAssignment(action: $action, spot: ${spot.id})';
}

/// Chọn hoạt động nghỉ ngơi xác định cho trưởng phòng tại [epoch].
///
/// Trong mỗi vòng `N` epoch (với `N = spots.length`), trưởng phòng lần lượt đi
/// qua đủ mọi điểm (uống cà phê, ngắm cảnh cửa sổ, đứng xem bảng biểu, ngồi
/// sofa nghỉ ngơi) và không bao giờ đứng lặp cùng một điểm ở hai epoch liền
/// nhau (kể cả khi chuyển sang vòng mới).
ManagerIdleAssignment? planManagerIdle({
  required int epoch,
  required List<OfficeManagerIdleSpot> spots,
}) {
  if (spots.isEmpty) return null;
  final sorted = List<OfficeManagerIdleSpot>.of(spots)
    ..sort((a, b) => a.id.compareTo(b.id));
  final n = sorted.length;
  if (n == 1) {
    return ManagerIdleAssignment(
      action: sorted.first.action,
      spot: sorted.first,
    );
  }
  if (n == 2) {
    final chosen = sorted[epoch & 1];
    return ManagerIdleAssignment(action: chosen.action, spot: chosen);
  }

  List<int> rawPermFor(int cycle) {
    final indices = [for (var i = 0; i < n; i++) i];
    for (var i = n - 1; i > 0; i--) {
      final j = loungeFnv1a32('manager-idle:$cycle:$i') % (i + 1);
      final tmp = indices[i];
      indices[i] = indices[j];
      indices[j] = tmp;
    }
    return indices;
  }

  final cycle = epoch >= 0 ? epoch ~/ n : -((-epoch + n - 1) ~/ n);
  final stepInCycle = epoch - cycle * n;
  final perm = rawPermFor(cycle);
  final prevLast = rawPermFor(cycle - 1).last;
  if (perm.first == prevLast) {
    final tmp = perm[0];
    perm[0] = perm[1];
    perm[1] = tmp;
  }

  final chosen = sorted[perm[stepInCycle]];
  return ManagerIdleAssignment(action: chosen.action, spot: chosen);
}
