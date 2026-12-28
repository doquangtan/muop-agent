import 'dart:ui' show Offset, Rect;

import '../domain/office_models.dart';
import 'furniture/office_furniture_kind.dart';

/// Chất liệu sàn của một phòng.
enum OfficeFloorMaterial { carpet, wood, tile, rug, concrete }

/// Chức năng của một phòng (hoặc hành lang).
enum OfficeRoomKind {
  managerOffice,
  conference,
  openPlan,
  qcLab,
  archive,
  reception,
  pantry,
  serverRoom,
  printRoom,
  storage,
  restroom,
  teamLead,
  hall;

  /// Bí danh cho phòng giải trí; giữ nguyên giá trị enum [pantry] để tương
  /// thích switch đủ nhánh ở bộ vẽ sàn ngoài phạm vi sửa đổi.
  static const OfficeRoomKind lounge = pantry;
}

/// Một phòng (hoặc hành lang) hình chữ nhật trên lưới, đơn vị ô lưới.
class OfficeRoomDef {
  const OfficeRoomDef({
    required this.id,
    required this.label,
    required this.kind,
    required this.rect,
    required this.floor,
    this.zone,
    this.glassWalls = false,
    this.stand,
  });

  final String id;
  final String label;
  final OfficeRoomKind kind;

  /// Khu vực nghiệp vụ của cảnh văn phòng; `null` với phòng phụ trợ.
  final OfficeZone? zone;
  final Rect rect;
  final OfficeFloorMaterial floor;

  /// Tường kính (phòng trưởng phòng, phòng trưởng nhóm).
  final bool glassWalls;

  /// Điểm đứng mặc định, nếu khác tâm phòng (ví dụ đầu bàn họp, sảnh chờ).
  final Offset? stand;

  bool get isHall => kind == OfficeRoomKind.hall;
}

/// Cửa nối hai khu vực liền kề; [point] nằm trên cạnh chung của hai hình chữ nhật.
class OfficeDoorDef {
  const OfficeDoorDef({
    required this.roomA,
    required this.roomB,
    required this.point,
    this.width = 1.2,
  });

  final String roomA;
  final String roomB;
  final Offset point;
  final double width;
}

/// Đoạn cửa sổ nằm trên tường ngoài.
class OfficeWindowDef {
  const OfficeWindowDef(this.a, this.b);

  final Offset a;
  final Offset b;
}

/// Mặt bằng cả tầng: phòng, hành lang, cửa và cửa sổ.
class OfficeFloorPlan {
  const OfficeFloorPlan({
    required this.rooms,
    required this.corridors,
    required this.doors,
    required this.windows,
  });

  /// Khung bao toàn bộ chân đế (chưa trừ vùng khuyết).
  static const frame = Rect.fromLTRB(0, 0, 32, 24);

  /// Vùng khuyết của chữ L (góc dưới bên phải), không có sàn.
  static const notch = Rect.fromLTRB(22, 14, 32, 24);

  final List<OfficeRoomDef> rooms;
  final List<OfficeRoomDef> corridors;
  final List<OfficeDoorDef> doors;
  final List<OfficeWindowDef> windows;

  /// Phòng rồi hành lang, theo thứ tự khai báo.
  List<OfficeRoomDef> get areas => [...rooms, ...corridors];

  OfficeRoomDef areaById(String id) =>
      areas.firstWhere((area) => area.id == id);
}

/// Loại đoạn tường.
enum OfficeWallKind { solid, glass, window }

/// Một đoạn tường thẳng, đã gộp cạnh chung và chừa khoảng hở cửa.
class OfficeWallSegment {
  const OfficeWallSegment(this.a, this.b, this.kind);

  final Offset a;
  final Offset b;
  final OfficeWallKind kind;

  bool get isHorizontal => a.dy == b.dy;
  double get length => (b - a).distance;
}

/// Mặt bằng chữ L trong khung 32 x 24, khuyết góc x 22..32, y 14..24.
const kOfficeFloorPlan = OfficeFloorPlan(
  rooms: [
    OfficeRoomDef(
      id: 'qc',
      label: 'Phòng QC',
      kind: OfficeRoomKind.qcLab,
      zone: OfficeZone.qcRoom,
      rect: Rect.fromLTRB(0, 0, 8, 7),
      floor: OfficeFloorMaterial.tile,
    ),
    OfficeRoomDef(
      id: 'archive',
      label: 'Lưu trữ tài liệu',
      kind: OfficeRoomKind.archive,
      zone: OfficeZone.docsRoom,
      rect: Rect.fromLTRB(8, 0, 15, 7),
      floor: OfficeFloorMaterial.wood,
    ),
    OfficeRoomDef(
      id: 'conference',
      label: 'Phòng họp',
      kind: OfficeRoomKind.conference,
      zone: OfficeZone.meetingRoom,
      rect: Rect.fromLTRB(15, 0, 23, 7),
      floor: OfficeFloorMaterial.carpet,
      stand: Offset(19, 1.2),
    ),
    OfficeRoomDef(
      id: 'manager',
      label: 'Trưởng phòng',
      kind: OfficeRoomKind.managerOffice,
      zone: OfficeZone.managerRoom,
      rect: Rect.fromLTRB(23, 0, 32, 7),
      floor: OfficeFloorMaterial.wood,
      glassWalls: true,
    ),
    OfficeRoomDef(
      id: 'pantry',
      label: 'Phòng giải trí',
      kind: OfficeRoomKind.lounge,
      zone: OfficeZone.lounge,
      rect: Rect.fromLTRB(0, 9, 7, 15),
      floor: OfficeFloorMaterial.wood,
    ),
    OfficeRoomDef(
      id: 'print',
      label: 'Phòng in ấn',
      kind: OfficeRoomKind.printRoom,
      rect: Rect.fromLTRB(0, 15, 7, 19),
      floor: OfficeFloorMaterial.concrete,
    ),
    OfficeRoomDef(
      id: 'server',
      label: 'Phòng máy chủ',
      kind: OfficeRoomKind.serverRoom,
      rect: Rect.fromLTRB(0, 19, 4, 24),
      floor: OfficeFloorMaterial.concrete,
    ),
    OfficeRoomDef(
      id: 'restroom',
      label: 'Vệ sinh',
      kind: OfficeRoomKind.restroom,
      rect: Rect.fromLTRB(4, 19, 7, 24),
      floor: OfficeFloorMaterial.tile,
    ),
    OfficeRoomDef(
      id: 'open_plan',
      label: 'Khu lập trình',
      kind: OfficeRoomKind.openPlan,
      zone: OfficeZone.codingFloor,
      rect: Rect.fromLTRB(9, 9, 22, 19),
      floor: OfficeFloorMaterial.carpet,
    ),
    OfficeRoomDef(
      id: 'team_lead',
      label: 'Trưởng nhóm',
      kind: OfficeRoomKind.teamLead,
      rect: Rect.fromLTRB(22, 9, 32, 14),
      floor: OfficeFloorMaterial.carpet,
      glassWalls: true,
    ),
    OfficeRoomDef(
      id: 'reception',
      label: 'Sảnh chờ',
      kind: OfficeRoomKind.reception,
      zone: OfficeZone.lobby,
      rect: Rect.fromLTRB(9, 19, 19, 24),
      floor: OfficeFloorMaterial.wood,
      stand: Offset(13.5, 21.7),
    ),
    OfficeRoomDef(
      id: 'storage',
      label: 'Kho',
      kind: OfficeRoomKind.storage,
      rect: Rect.fromLTRB(19, 19, 22, 24),
      floor: OfficeFloorMaterial.concrete,
    ),
  ],
  corridors: [
    OfficeRoomDef(
      id: 'hall_main',
      label: 'Hành lang chính',
      kind: OfficeRoomKind.hall,
      rect: Rect.fromLTRB(0, 7, 32, 9),
      floor: OfficeFloorMaterial.concrete,
    ),
    OfficeRoomDef(
      id: 'hall_side',
      label: 'Hành lang phụ',
      kind: OfficeRoomKind.hall,
      rect: Rect.fromLTRB(7, 9, 9, 24),
      floor: OfficeFloorMaterial.concrete,
    ),
  ],
  doors: [
    OfficeDoorDef(roomA: 'qc', roomB: 'hall_main', point: Offset(4, 7)),
    OfficeDoorDef(roomA: 'archive', roomB: 'hall_main', point: Offset(13.5, 7)),
    OfficeDoorDef(
      roomA: 'conference',
      roomB: 'hall_main',
      point: Offset(19, 7),
    ),
    OfficeDoorDef(roomA: 'manager', roomB: 'hall_main', point: Offset(27.5, 7)),
    OfficeDoorDef(
      roomA: 'hall_main',
      roomB: 'hall_side',
      point: Offset(8, 9),
      width: 2,
    ),
    OfficeDoorDef(roomA: 'pantry', roomB: 'hall_side', point: Offset(7, 12)),
    OfficeDoorDef(roomA: 'print', roomB: 'hall_side', point: Offset(7, 17)),
    OfficeDoorDef(roomA: 'print', roomB: 'server', point: Offset(2, 19)),
    OfficeDoorDef(
      roomA: 'restroom',
      roomB: 'hall_side',
      point: Offset(7, 21.5),
    ),
    OfficeDoorDef(
      roomA: 'open_plan',
      roomB: 'hall_main',
      point: Offset(15.5, 9),
    ),
    OfficeDoorDef(roomA: 'open_plan', roomB: 'hall_side', point: Offset(9, 16)),
    OfficeDoorDef(roomA: 'team_lead', roomB: 'hall_main', point: Offset(27, 9)),
    OfficeDoorDef(roomA: 'reception', roomB: 'hall_side', point: Offset(9, 22)),
    OfficeDoorDef(
      roomA: 'reception',
      roomB: 'storage',
      point: Offset(19, 20.5),
    ),
  ],
  windows: [
    // Tường tây.
    OfficeWindowDef(Offset(0, 1.5), Offset(0, 3)),
    OfficeWindowDef(Offset(0, 4), Offset(0, 5.5)),
    OfficeWindowDef(Offset(0, 7.2), Offset(0, 8.8)),
    OfficeWindowDef(Offset(0, 10), Offset(0, 11.8)),
    OfficeWindowDef(Offset(0, 13), Offset(0, 14.5)),
    OfficeWindowDef(Offset(0, 16), Offset(0, 18)),
    // Tường bắc.
    OfficeWindowDef(Offset(21.3, 0), Offset(22.9, 0)),
    // Tường đông của hành lang chính.
    OfficeWindowDef(Offset(32, 7.2), Offset(32, 8.8)),
    // Tường nam.
    OfficeWindowDef(Offset(5, 24), Offset(6.2, 24)),
    OfficeWindowDef(Offset(7.3, 24), Offset(8.7, 24)),
    OfficeWindowDef(Offset(9.8, 24), Offset(12.6, 24)),
    OfficeWindowDef(Offset(15.8, 24), Offset(18.2, 24)),
    // Tường đông của khu lập trình và kho (sát vùng khuyết).
    OfficeWindowDef(Offset(22, 14.5), Offset(22, 16.2)),
    OfficeWindowDef(Offset(22, 17), Offset(22, 18.6)),
    OfficeWindowDef(Offset(22, 20), Offset(22, 23)),
  ],
);

/// Toàn bộ nội thất, theo thứ tự ổn định: thứ tự bàn trong khu lập trình
/// chính là thứ tự `deskSlots`, thứ tự bàn thí nghiệm là `qcSeats`, thứ tự ghế
/// phòng lưu trữ là `docsSeats`.
final List<OfficeFurniture> kOfficeFurniture = List.unmodifiable(
  _buildOfficeFurniture(),
);

List<OfficeFurniture> _buildOfficeFurniture() {
  final items = <OfficeFurniture>[];

  void add(
    OfficeFurnitureKind kind,
    double x,
    double y, {
    int q = 0,
    int v = 0,
    double? w,
    double? d,
  }) {
    items.add(
      OfficeFurniture(
        kind,
        x,
        y,
        quarterTurns: q,
        variant: v,
        width: w,
        depth: d,
      ),
    );
  }

  // Viết tắt để dòng dữ liệu gọn.
  const desk = OfficeFurnitureKind.workDesk;
  const chair = OfficeFurnitureKind.officeChair;
  const plant = OfficeFurnitureKind.plantLarge;
  const plantS = OfficeFurnitureKind.plantSmall;
  const shelf = OfficeFurnitureKind.bookshelf;
  const cabinet = OfficeFurnitureKind.filingCabinet;
  const clock = OfficeFurnitureKind.wallClock;
  const board = OfficeFurnitureKind.whiteboard;
  const lamp = OfficeFurnitureKind.floorLamp;
  const cooler = OfficeFurnitureKind.waterCooler;
  const printer = OfficeFurnitureKind.printer;
  const rug = OfficeFurnitureKind.rug;
  const box = OfficeFurnitureKind.storageBox;
  const rack = OfficeFurnitureKind.serverRack;
  const stall = OfficeFurnitureKind.toiletStall;
  const sink = OfficeFurnitureKind.sink;
  const round = OfficeFurnitureKind.roundTable;
  const sofa = OfficeFurnitureKind.sofa;
  const arm = OfficeFurnitureKind.armchair;
  const coffee = OfficeFurnitureKind.coffeeTable;
  const counter = OfficeFurnitureKind.kitchenCounter;
  const fridge = OfficeFurnitureKind.fridge;

  // ---- Phòng QC (0,0)-(8,7): 12 bàn thí nghiệm, 3 cột x 4 hàng ----
  for (final y in const [1.45, 2.75, 4.05, 5.35]) {
    for (final x in const [1.4, 4.0, 6.6]) {
      add(OfficeFurnitureKind.labBench, x, y, w: 2.0, d: 0.8);
    }
  }
  add(cabinet, 0.45, 0.35);
  add(printer, 2.0, 0.4);
  add(board, 4.4, 0.075);
  add(clock, 6.2, 0.05);
  add(cabinet, 7.55, 0.35);
  add(plant, 7.5, 6.5);
  add(box, 0.5, 6.4);
  add(lamp, 2.0, 6.6);
  add(plantS, 5.5, 6.6);

  // ---- Phòng lưu trữ (8,0)-(15,7): kệ sách, hai bàn đọc, 12 ghế đọc ----
  add(rug, 11.5, 4.1, w: 4.0, d: 5.4, v: 1);
  for (final x in const [9.0, 11.0, 13.0]) {
    add(shelf, x, 0.3);
  }
  for (final y in const [1.6, 3.6, 5.6]) {
    add(shelf, 8.3, y, q: 1);
  }
  for (final y in const [1.6, 3.6]) {
    add(shelf, 14.7, y, q: 1);
  }
  add(clock, 14.5, 0.05);
  add(cabinet, 14.65, 5.1, q: 1);
  add(plant, 14.55, 6.45);
  add(cabinet, 9.6, 6.55);
  add(lamp, 8.9, 6.7);
  for (final y in const [2.8, 5.4]) {
    add(OfficeFurnitureKind.meetingTable, 11.5, y, w: 3.0, d: 1.2);
  }
  // Ghế phía bắc quay xuống nam, ghế phía nam quay lên bắc.
  for (final x in const [10.5, 11.5, 12.5]) {
    add(chair, x, 1.9, q: 2);
  }
  for (final x in const [10.5, 11.5, 12.5]) {
    add(chair, x, 3.7);
  }
  for (final x in const [10.5, 11.5, 12.5]) {
    add(chair, x, 4.5, q: 2);
  }
  for (final x in const [10.5, 11.5, 12.5]) {
    add(chair, x, 6.3);
  }

  // ---- Phòng họp (15,0)-(23,7): bàn 10 ghế ----
  add(rug, 19, 3.7, w: 6.6, d: 4.6);
  add(OfficeFurnitureKind.meetingTable, 19, 3.6);
  for (final x in const [17.2, 18.4, 19.6, 20.8]) {
    add(chair, x, 2.4, q: 2);
    add(chair, x, 4.8);
  }
  add(chair, 16.2, 3.6, q: 1);
  add(chair, 21.8, 3.6, q: 3);
  add(board, 19, 0.075, w: 4.0);
  add(clock, 16.0, 0.05);
  add(plant, 15.5, 0.6);
  add(plant, 22.5, 0.6);
  add(plant, 15.5, 6.4);
  add(plant, 22.5, 6.4);
  add(shelf, 22.7, 2.0, q: 1);
  add(cooler, 15.5, 4.0);
  add(lamp, 22.6, 4.5);

  // ---- Phòng trưởng phòng (23,0)-(32,7): kính ----
  add(OfficeFurnitureKind.managerDesk, 27.5, 2.1, q: 2, d: 1.2);
  add(chair, 27.5, 1.2, q: 2);
  add(shelf, 24.0, 0.3);
  add(board, 27.5, 0.075);
  add(clock, 29.3, 0.05);
  add(shelf, 31.0, 0.3);
  add(shelf, 23.3, 1.6, q: 1);
  add(shelf, 31.7, 1.6, q: 1);
  add(rug, 25.5, 5.3);
  add(sofa, 25.5, 6.4);
  add(coffee, 25.5, 4.9);
  add(arm, 23.9, 4.9, q: 1);
  add(arm, 27.3, 4.9, q: 3);
  add(round, 30.3, 4.8);
  add(chair, 29.0, 4.8, q: 1);
  add(chair, 31.6, 4.8, q: 3);
  add(chair, 30.3, 3.8, q: 2);
  add(chair, 30.3, 5.8);
  add(plant, 23.5, 6.5);
  add(plant, 31.5, 6.5);
  add(plant, 23.5, 3.3);
  add(lamp, 31.6, 3.2);

  // ---- Phòng trưởng nhóm (22,9)-(32,14): kính ----
  for (final x in const [23.2, 25.0, 29.0, 30.8]) {
    add(desk, x, 11.4, w: 1.5, d: 1.0);
    add(chair, x, 12.2);
  }
  add(shelf, 23.0, 9.3);
  add(cabinet, 24.9, 9.35);
  add(board, 29.5, 9.075);
  add(clock, 31.2, 9.05);
  add(round, 27.0, 12.9);
  add(chair, 25.8, 12.9, q: 1);
  add(chair, 28.2, 12.9, q: 3);
  add(chair, 27.0, 11.7, q: 2);
  add(plant, 22.5, 13.5);
  add(plant, 31.5, 13.5);
  add(plant, 31.5, 9.5);
  add(cooler, 22.5, 10.2);

  // ---- Phòng giải trí (0,9)-(7,15): xem phim, cà phê, trò chuyện ----
  // Khu xem phim: thảm ấm, TV treo tường bắc, 2 sofa song song, 2 armchair, bàn trà.
  add(rug, 4.2, 11.2, w: 4.4, d: 3.4, v: 1);
  add(OfficeFurnitureKind.wallTv, 4.2, 9.06);
  add(clock, 2.45, 9.05);
  add(lamp, 1.55, 9.25);
  add(coffee, 4.2, 10.05);
  add(arm, 2.45, 10.15, q: 3);
  add(arm, 5.95, 10.15, q: 1, v: 1);
  add(sofa, 4.2, 11.2, q: 2);
  add(sofa, 4.2, 12.4, q: 2, v: 1);
  // Khu cà phê dọc tường tây: tủ lạnh, máy pha riêng cạnh quầy, máy bán hàng, cây nước.
  add(fridge, 0.45, 9.45, q: 3);
  add(OfficeFurnitureKind.coffeeMachine, 0.4, 10.35, q: 3);
  add(counter, 0.4, 11.9, q: 3, w: 2.2);
  add(OfficeFurnitureKind.vendingMachine, 0.45, 13.6, q: 3);
  add(cooler, 0.35, 14.55, q: 3);
  // Khu trò chuyện góc nam & đông-nam: 2 bàn tròn và cây xanh.
  add(round, 3.1, 14.05, q: 1, w: 0.9, d: 0.9);
  add(round, 5.25, 14.05, q: 1, v: 1, w: 0.9, d: 0.9);
  add(plant, 6.55, 14.55);
  add(plantS, 6.65, 13.45);
  add(plantS, 6.65, 9.35, v: 1);

  // ---- Phòng in ấn (0,15)-(7,19) ----
  add(printer, 1.0, 15.5);
  add(printer, 2.3, 15.5, v: 1);
  add(printer, 3.5, 15.5);
  add(shelf, 5.0, 15.3);
  add(plant, 6.5, 15.5);
  add(desk, 3.0, 17.0, w: 1.5, d: 1.0);
  add(chair, 3.0, 17.8);
  add(printer, 5.4, 17.3, v: 2);
  add(counter, 5.4, 18.6);
  add(box, 0.5, 16.8);
  add(box, 0.5, 17.7, v: 1);
  add(cabinet, 0.45, 18.55);
  add(clock, 6.95, 18.0, q: 1);

  // ---- Phòng máy chủ (0,19)-(4,24) ----
  for (final y in const [19.6, 20.6, 21.6, 22.6]) {
    add(rack, 0.5, y, q: 1);
    add(rack, 3.5, y, q: 1, v: 1);
  }
  add(rack, 2.0, 23.5);
  add(desk, 2.0, 21.6, w: 1.5, d: 1.0);
  add(chair, 2.0, 22.4);

  // ---- Vệ sinh (4,19)-(7,24) ----
  for (final y in const [20.2, 21.3, 22.4]) {
    add(stall, 4.7, y, q: 1);
  }
  add(sink, 6.1, 19.3);
  add(sink, 6.7, 23.2, q: 1);
  add(plantS, 5.5, 23.6);

  // ---- Kho (19,19)-(22,24) ----
  add(shelf, 21.7, 20.0, q: 1);
  add(shelf, 21.7, 22.0, q: 1);
  add(cabinet, 19.5, 19.35);
  add(cabinet, 20.55, 19.35, v: 1);
  add(box, 19.5, 22.4);
  add(box, 20.5, 22.4, v: 1);
  add(box, 19.5, 23.5);
  add(box, 20.5, 23.5, v: 1);
  add(box, 21.3, 23.5);

  // ---- Sảnh chờ (9,19)-(19,24) ----
  add(rug, 13.5, 21.7);
  add(OfficeFurnitureKind.receptionDesk, 15.5, 20.3);
  add(chair, 15.5, 19.3, q: 2);
  add(sofa, 11.2, 23.4);
  add(coffee, 11.2, 22.2);
  add(OfficeFurnitureKind.entranceMat, 14.5, 23.45);
  add(OfficeFurnitureKind.stairs, 17.5, 23.0, q: 1);
  add(plant, 9.5, 19.5);
  add(plant, 9.5, 23.5);
  add(plant, 18.4, 21.6);
  add(cooler, 18.6, 19.5);
  add(lamp, 10.4, 20.2);
  add(OfficeFurnitureKind.vendingMachine, 11.0, 19.5);
  add(clock, 12.8, 19.05);

  // ---- Khu lập trình (9,9)-(22,19): 3 cụm x 4 bàn, vách ngăn ----
  for (final cx in const [11.6, 15.65, 19.7]) {
    // Hàng bắc: người ngồi phía bắc bàn, nhìn xuống nam (quarterTurns 2).
    for (final dx in const [-0.85, 0.85]) {
      add(desk, cx + dx, 11.825, q: 2, w: 1.5, d: 1.0);
      add(chair, cx + dx, 11.025, q: 2);
    }
    // Hàng nam: người ngồi phía nam bàn, nhìn lên bắc (quarterTurns 0).
    for (final dx in const [-0.85, 0.85]) {
      add(desk, cx + dx, 12.975, w: 1.5, d: 1.0);
      add(chair, cx + dx, 13.775);
    }
    add(OfficeFurnitureKind.cubiclePanel, cx, 12.4, w: 3.2);
    add(OfficeFurnitureKind.cubiclePanel, cx, 11.825, q: 1, w: 1.0);
    add(OfficeFurnitureKind.cubiclePanel, cx, 12.975, q: 1, w: 1.0);
  }
  add(board, 11.0, 9.075);
  add(clock, 13.0, 9.05);
  add(board, 19.0, 9.075);
  add(OfficeFurnitureKind.phoneBooth, 21.2, 10.0);
  add(plant, 9.6, 9.6);
  add(plant, 13.6, 9.6);
  add(plant, 13.63, 14.45);
  add(plant, 17.65, 14.45);
  add(plant, 9.5, 14.5);
  add(plant, 21.5, 14.5);
  add(shelf, 10.2, 18.7);
  add(shelf, 12.2, 18.7);
  add(cabinet, 13.65, 18.65);
  add(cabinet, 14.55, 18.65, v: 1);
  add(printer, 16.0, 18.6);
  add(printer, 17.2, 18.6, v: 1);
  add(cooler, 18.2, 18.7);
  add(rug, 19.8, 17.0);
  add(sofa, 19.8, 18.3);
  add(coffee, 19.8, 16.9);
  add(arm, 21.3, 16.9, q: 3);
  add(arm, 18.0, 16.9, q: 1);
  add(round, 14.0, 16.2);
  add(chair, 14.0, 15.2, q: 2);
  add(chair, 14.0, 17.2);
  add(chair, 13.0, 16.2, q: 1);
  add(chair, 15.0, 16.2, q: 3);
  add(lamp, 21.6, 15.6);

  return items;
}
