import 'dart:ui';

/// Các loại nội thất hỗ trợ trên sơ đồ mặt bằng văn phòng.
enum OfficeFurnitureKind {
  workDesk,
  managerDesk,
  cubiclePanel,
  meetingTable,
  officeChair,
  sofa,
  armchair,
  coffeeTable,
  receptionDesk,
  bookshelf,
  filingCabinet,
  serverRack,
  printer,
  vendingMachine,
  fridge,
  kitchenCounter,
  roundTable,
  whiteboard,
  plantLarge,
  plantSmall,
  waterCooler,
  rug,
  stairs,
  toiletStall,
  sink,
  labBench,
  storageBox,
  phoneBooth,
  floorLamp,
  wallClock,
  entranceMat,
  wallTv,
  coffeeMachine,
}

/// Thông tin mặc định cho từng loại nội thất ở hướng `quarterTurns = 0`.
extension OfficeFurnitureKindInfo on OfficeFurnitureKind {
  /// Kích thước mặc định theo ô lưới: `width` theo trục `gx`, `height` theo trục `gy`.
  Size get defaultSize => switch (this) {
    OfficeFurnitureKind.workDesk => const Size(1.8, 1.5),
    OfficeFurnitureKind.managerDesk => const Size(2.6, 1.8),
    OfficeFurnitureKind.cubiclePanel => const Size(1.8, 0.15),
    OfficeFurnitureKind.meetingTable => const Size(5.0, 1.8),
    OfficeFurnitureKind.officeChair => const Size(0.6, 0.6),
    OfficeFurnitureKind.sofa => const Size(2.4, 1.0),
    OfficeFurnitureKind.armchair => const Size(1.0, 1.0),
    OfficeFurnitureKind.coffeeTable => const Size(1.2, 0.7),
    OfficeFurnitureKind.receptionDesk => const Size(3.2, 1.2),
    OfficeFurnitureKind.bookshelf => const Size(2.0, 0.6),
    OfficeFurnitureKind.filingCabinet => const Size(0.9, 0.7),
    OfficeFurnitureKind.serverRack => const Size(0.9, 1.0),
    OfficeFurnitureKind.printer => const Size(1.0, 0.8),
    OfficeFurnitureKind.vendingMachine => const Size(1.0, 0.9),
    OfficeFurnitureKind.fridge => const Size(0.9, 0.9),
    OfficeFurnitureKind.kitchenCounter => const Size(3.0, 0.8),
    OfficeFurnitureKind.roundTable => const Size(1.4, 1.4),
    OfficeFurnitureKind.whiteboard => const Size(2.0, 0.15),
    OfficeFurnitureKind.plantLarge => const Size(0.7, 0.7),
    OfficeFurnitureKind.plantSmall => const Size(0.4, 0.4),
    OfficeFurnitureKind.waterCooler => const Size(0.5, 0.5),
    OfficeFurnitureKind.rug => const Size(3.0, 2.0),
    OfficeFurnitureKind.stairs => const Size(2.0, 3.0),
    OfficeFurnitureKind.toiletStall => const Size(1.0, 1.4),
    OfficeFurnitureKind.sink => const Size(1.2, 0.6),
    OfficeFurnitureKind.labBench => const Size(2.2, 1.2),
    OfficeFurnitureKind.storageBox => const Size(0.8, 0.8),
    OfficeFurnitureKind.phoneBooth => const Size(1.2, 1.2),
    OfficeFurnitureKind.floorLamp => const Size(0.3, 0.3),
    OfficeFurnitureKind.wallClock => const Size(0.3, 0.1),
    OfficeFurnitureKind.entranceMat => const Size(1.6, 1.0),
    OfficeFurnitureKind.wallTv => const Size(1.6, 0.12),
    OfficeFurnitureKind.coffeeMachine => const Size(0.7, 0.7),
  };

  /// Nằm sát sàn và không gây va chạm.
  bool get isFloorDecal =>
      this == OfficeFurnitureKind.rug ||
      this == OfficeFurnitureKind.entranceMat;

  /// Gắn trên tường thay vì đặt tự do trên sàn.
  bool get isWallMounted =>
      this == OfficeFurnitureKind.whiteboard ||
      this == OfficeFurnitureKind.wallClock ||
      this == OfficeFurnitureKind.wallTv;

  /// Vị trí ngồi/đứng của người dùng tương đối so với tâm ở `quarterTurns = 0`.
  Offset? get seatOffset => switch (this) {
    OfficeFurnitureKind.workDesk => const Offset(0, 0.5),
    OfficeFurnitureKind.managerDesk => const Offset(0, 0.6),
    OfficeFurnitureKind.labBench => const Offset(0, 0.55),
    OfficeFurnitureKind.officeChair => Offset.zero,
    _ => null,
  };
}

/// Một món nội thất đặt trên mặt bằng văn phòng.
class OfficeFurniture {
  /// Tạo nội thất với tâm `(gx, gy)` theo ô lưới; `quarterTurns` được chuẩn hoá về `0..3`.
  const OfficeFurniture(
    this.kind,
    this.gx,
    this.gy, {
    int quarterTurns = 0,
    this.variant = 0,
    this.width,
    this.depth,
  }) : quarterTurns = quarterTurns % 4;

  final OfficeFurnitureKind kind;
  final double gx;
  final double gy;

  /// Số lần xoay 90° (chuẩn hoá `0..3`), mỗi lần biến `(x, y)` thành `(-y, x)`.
  final int quarterTurns;

  /// Biến thể màu sắc hoặc kiểu dáng.
  final int variant;

  /// Ghi đè chiều rộng (`gx`) mặc định ở `quarterTurns = 0`.
  final double? width;

  /// Ghi đè chiều sâu (`gy`) mặc định ở `quarterTurns = 0`.
  final double? depth;

  /// Kích thước đã áp dụng ghi đè, chưa xoay.
  Size get size {
    final base = kind.defaultSize;
    return Size(width ?? base.width, depth ?? base.height);
  }

  /// Kích thước sau khi xoay; hoán đổi rộng/sâu khi `quarterTurns` lẻ.
  Size get rotatedSize {
    final s = size;
    return quarterTurns.isOdd ? Size(s.height, s.width) : s;
  }

  /// Vùng chiếm chỗ trên sàn (trục `gx`, `gy`) sau khi xoay.
  Rect get footprint {
    final s = rotatedSize;
    return Rect.fromCenter(
      center: Offset(gx, gy),
      width: s.width,
      height: s.height,
    );
  }

  /// Toạ độ ngồi/đứng trên sàn sau khi xoay; `null` nếu loại này không có chỗ ngồi.
  Offset? get seatPoint {
    final local = kind.seatOffset;
    if (local == null) return null;
    final rotated = switch (quarterTurns) {
      1 => Offset(-local.dy, local.dx),
      2 => Offset(-local.dx, -local.dy),
      3 => Offset(local.dy, -local.dx),
      _ => local,
    };
    return Offset(gx + rotated.dx, gy + rotated.dy);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OfficeFurniture &&
          other.kind == kind &&
          other.gx == gx &&
          other.gy == gy &&
          other.quarterTurns == quarterTurns &&
          other.variant == variant &&
          other.width == width &&
          other.depth == depth;

  @override
  int get hashCode =>
      Object.hash(kind, gx, gy, quarterTurns, variant, width, depth);
}
