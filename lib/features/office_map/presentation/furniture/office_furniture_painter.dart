import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/office_map/presentation/furniture/office_furniture_kind.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_iso_primitives.dart';
import 'package:muop_agent/features/office_map/presentation/furniture/office_palette.dart';

/// Bộ vẽ thư viện nội thất vector 3D isometric cho sơ đồ văn phòng.
///
/// Hỗ trợ đầy đủ 33 loại [OfficeFurnitureKind], 4 hướng xoay (`quarterTurns` 0..3)
/// và nhiều biến thể (`variant`), luôn nằm gọn trong `footprint` với chiều cao
/// tối đa `1.6` ô lưới theo trục `z`, xác định tuyệt đối (deterministic) và
/// không làm thay đổi trạng thái [Canvas] sau khi trả về.
class OfficeFurniturePainterKit {
  OfficeFurniturePainterKit({required this.project, required this.palette})
    : _iso = OfficeIsoPrimitives(project: project);

  final IsoProject project;
  final OfficePalette palette;
  final OfficeIsoPrimitives _iso;

  /// Khoá sắp xếp độ sâu theo thuật toán người họa sĩ:
  /// `gx + gy` của góc xa nhất (`right`, `bottom`) của `item.footprint`.
  double depthOf(OfficeFurniture item) {
    final fp = item.footprint;
    return fp.right + fp.bottom;
  }

  /// Vẽ đúng một món nội thất [item] lên [canvas].
  void paint(Canvas canvas, OfficeFurniture item) {
    final f = _LocalFrame(item: item, iso: _iso, palette: palette);
    switch (item.kind) {
      case OfficeFurnitureKind.workDesk:
        _paintWorkDesk(canvas, f);
      case OfficeFurnitureKind.managerDesk:
        _paintManagerDesk(canvas, f);
      case OfficeFurnitureKind.cubiclePanel:
        _paintCubiclePanel(canvas, f);
      case OfficeFurnitureKind.meetingTable:
        _paintMeetingTable(canvas, f);
      case OfficeFurnitureKind.officeChair:
        _paintOfficeChair(canvas, f);
      case OfficeFurnitureKind.sofa:
        _paintSofa(canvas, f);
      case OfficeFurnitureKind.armchair:
        _paintArmchair(canvas, f);
      case OfficeFurnitureKind.coffeeTable:
        _paintCoffeeTable(canvas, f);
      case OfficeFurnitureKind.receptionDesk:
        _paintReceptionDesk(canvas, f);
      case OfficeFurnitureKind.bookshelf:
        _paintBookshelf(canvas, f);
      case OfficeFurnitureKind.filingCabinet:
        _paintFilingCabinet(canvas, f);
      case OfficeFurnitureKind.serverRack:
        _paintServerRack(canvas, f);
      case OfficeFurnitureKind.printer:
        _paintPrinter(canvas, f);
      case OfficeFurnitureKind.vendingMachine:
        _paintVendingMachine(canvas, f);
      case OfficeFurnitureKind.fridge:
        _paintFridge(canvas, f);
      case OfficeFurnitureKind.kitchenCounter:
        _paintKitchenCounter(canvas, f);
      case OfficeFurnitureKind.roundTable:
        _paintRoundTable(canvas, f);
      case OfficeFurnitureKind.whiteboard:
        _paintWhiteboard(canvas, f);
      case OfficeFurnitureKind.plantLarge:
        _paintPlantLarge(canvas, f);
      case OfficeFurnitureKind.plantSmall:
        _paintPlantSmall(canvas, f);
      case OfficeFurnitureKind.waterCooler:
        _paintWaterCooler(canvas, f);
      case OfficeFurnitureKind.rug:
        _paintRug(canvas, f);
      case OfficeFurnitureKind.stairs:
        _paintStairs(canvas, f);
      case OfficeFurnitureKind.toiletStall:
        _paintToiletStall(canvas, f);
      case OfficeFurnitureKind.sink:
        _paintSink(canvas, f);
      case OfficeFurnitureKind.labBench:
        _paintLabBench(canvas, f);
      case OfficeFurnitureKind.storageBox:
        _paintStorageBox(canvas, f);
      case OfficeFurnitureKind.phoneBooth:
        _paintPhoneBooth(canvas, f);
      case OfficeFurnitureKind.floorLamp:
        _paintFloorLamp(canvas, f);
      case OfficeFurnitureKind.wallClock:
        _paintWallClock(canvas, f);
      case OfficeFurnitureKind.entranceMat:
        _paintEntranceMat(canvas, f);
      case OfficeFurnitureKind.wallTv:
        _paintWallTv(canvas, f);
      case OfficeFurnitureKind.coffeeMachine:
        _paintCoffeeMachine(canvas, f);
    }
  }

  // ---------------------------------------------------------------------------
  // 1. BÀN LÀM VIỆC & BÀN TRƯỞNG PHÒNG & VÁCH NGĂN
  // ---------------------------------------------------------------------------

  void _paintWorkDesk(Canvas canvas, _LocalFrame f) {
    final wood = f.variant == 1 ? palette.woodWarm : palette.woodLight;
    final accent = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.94, -0.90, 0.94, 0.08);
    f.shadowEllipse(canvas, 0, 0.56, 0.34, 0.34);

    f.drawSorted(canvas, [
      _Part(f.rect(-0.92, -0.88, 0.92, 0.06), () {
        // Bốn chân kim loại mảnh + thanh giằng sau.
        f.box(canvas, -0.88, -0.84, -0.78, -0.70, 0.0, 0.36, palette.metalDark);
        f.box(canvas, 0.78, -0.84, 0.88, -0.70, 0.0, 0.36, palette.metalDark);
        f.box(canvas, -0.88, -0.06, -0.78, 0.04, 0.0, 0.36, palette.metalDark);
        f.box(canvas, 0.78, -0.06, 0.88, 0.04, 0.0, 0.36, palette.metalDark);
        f.box(
          canvas,
          -0.78,
          -0.82,
          0.78,
          -0.74,
          0.14,
          0.34,
          palette.plasticGray,
        );

        // Hộc tủ ngăn kéo nhỏ dưới bên phải mặt bàn.
        f.box(
          canvas,
          0.44,
          -0.78,
          0.86,
          0.02,
          0.02,
          0.35,
          palette.plasticLight,
        );
        f.frontQuad(
          canvas,
          0.48,
          0.82,
          0.02,
          0.06,
          0.18,
          palette.plasticGray.top,
          stroke: palette.outline,
        );
        f.frontQuad(
          canvas,
          0.48,
          0.82,
          0.02,
          0.20,
          0.32,
          palette.plasticGray.top,
          stroke: palette.outline,
        );
        f.frontLine(
          canvas,
          0.58,
          0.72,
          0.02,
          0.12,
          palette.outlineStrong,
          width: 1.1,
        );
        f.frontLine(
          canvas,
          0.58,
          0.72,
          0.02,
          0.26,
          palette.outlineStrong,
          width: 1.1,
        );

        // Mặt bàn gỗ.
        f.box(canvas, -0.92, -0.88, 0.92, 0.06, 0.35, 0.41, wood);

        // Tấm lót bàn (biến thể 2) hoặc bàn phím + chuột.
        if (f.variant == 2) {
          f.topQuad(canvas, -0.46, -0.34, 0.44, 0.02, 0.415, accent.right);
        }
        // Bàn phím & chuột.
        f.box(canvas, -0.32, -0.26, 0.22, -0.06, 0.41, 0.43, palette.metalDark);
        f.box(
          canvas,
          0.30,
          -0.22,
          0.42,
          -0.08,
          0.41,
          0.43,
          palette.plasticGray,
        );

        // Màn hình (1 màn hình ở biến thể 0/2, 2 màn hình ở biến thể 1).
        if (f.variant == 1) {
          _drawMonitor(
            canvas,
            f,
            uCenter: -0.34,
            vBack: -0.66,
            halfSpan: 0.30,
            baseZ: 0.41,
            height: 0.32,
          );
          _drawMonitor(
            canvas,
            f,
            uCenter: 0.30,
            vBack: -0.66,
            halfSpan: 0.30,
            baseZ: 0.41,
            height: 0.32,
          );
        } else {
          _drawMonitor(
            canvas,
            f,
            uCenter: -0.04,
            vBack: -0.68,
            halfSpan: 0.38,
            baseZ: 0.41,
            height: 0.36,
          );
        }

        // Vật dụng trang trí trên bàn theo biến thể.
        if (f.variant == 0) {
          // Chồng tài liệu trắng + cốc cà phê.
          f.box(
            canvas,
            -0.80,
            -0.44,
            -0.48,
            -0.10,
            0.41,
            0.44,
            _flatMat(palette.paper),
          );
          f.topLine(
            canvas,
            -0.74,
            -0.36,
            -0.54,
            -0.36,
            0.445,
            palette.paperLine,
          );
          f.topLine(
            canvas,
            -0.74,
            -0.26,
            -0.56,
            -0.26,
            0.445,
            palette.paperLine,
          );
          f.cylinder(
            canvas,
            0.68,
            -0.26,
            0.08,
            0.08,
            0.41,
            0.50,
            palette.terracotta,
          );
        } else if (f.variant == 1) {
          // Sổ tay màu.
          f.box(canvas, -0.82, -0.36, -0.52, -0.08, 0.41, 0.435, accent);
          f.cylinder(
            canvas,
            0.72,
            -0.20,
            0.07,
            0.07,
            0.41,
            0.49,
            palette.plasticLight,
          );
        } else {
          // Chậu cây mini + kẹp hồ sơ.
          f.cylinder(
            canvas,
            -0.72,
            -0.56,
            0.09,
            0.09,
            0.41,
            0.50,
            palette.terracotta,
          );
          f.orb(
            canvas,
            -0.72,
            -0.56,
            0.56,
            0.11,
            0.11,
            0.09,
            palette.foliage[0],
          );
          f.box(
            canvas,
            0.54,
            -0.52,
            0.82,
            -0.14,
            0.41,
            0.435,
            _flatMat(palette.paper),
          );
        }
      }),
      _Part(f.rect(-0.34, 0.22, 0.34, 0.88), () {
        _drawIntegratedChair(
          canvas,
          f,
          uCenter: 0,
          vCenter: 0.56,
          halfU: 0.30,
          halfV: 0.28,
          backOnPositiveV: true,
          fabric: accent,
          highBack: false,
        );
      }),
    ]);
  }

  void _paintManagerDesk(Canvas canvas, _LocalFrame f) {
    final wood = f.variant == 2 ? palette.woodWarm : palette.woodDark;
    final leather = palette.fabricFor(f.variant == 0 ? 0 : f.variant + 1);

    f.shadowRect(canvas, -0.94, -0.92, 0.94, 0.16);
    f.shadowEllipse(canvas, 0, 0.58, 0.28, 0.28);

    f.drawSorted(canvas, [
      _Part(f.rect(-0.94, -0.90, 0.94, 0.14), () {
        // Phần thân bàn điều hành ốp gỗ liền khối + hộc phụ chữ L bên trái.
        f.box(canvas, -0.92, -0.88, -0.52, 0.12, 0.0, 0.38, wood);
        f.box(canvas, 0.52, -0.88, 0.92, 0.12, 0.0, 0.38, wood);
        // Tấm chắn trước trang trọng có đường viền kim loại.
        f.box(canvas, -0.52, -0.86, 0.52, -0.66, 0.04, 0.38, wood);
        f.backLine(
          canvas,
          -0.44,
          0.44,
          -0.86,
          0.22,
          palette.metalLight.top,
          width: 1.2,
        );
        // Ngăn kéo phía hộc phải (nhìn thấy khi mặt trước quay về camera).
        f.frontQuad(
          canvas,
          0.56,
          0.88,
          0.12,
          0.06,
          0.19,
          palette.woodLight.left,
          stroke: palette.outline,
        );
        f.frontQuad(
          canvas,
          0.56,
          0.88,
          0.12,
          0.21,
          0.34,
          palette.woodLight.left,
          stroke: palette.outline,
        );
        f.frontLine(
          canvas,
          0.66,
          0.78,
          0.12,
          0.125,
          palette.metalLight.top,
          width: 1.2,
        );
        f.frontLine(
          canvas,
          0.66,
          0.78,
          0.12,
          0.275,
          palette.metalLight.top,
          width: 1.2,
        );

        // Mặt bàn gỗ lớn dày dặn.
        f.box(canvas, -0.94, -0.90, 0.94, 0.14, 0.38, 0.45, wood);
        // Tấm da lót bàn điều hành ở trung tâm.
        f.topQuad(
          canvas,
          -0.42,
          -0.46,
          0.42,
          0.04,
          0.455,
          palette.metalDark.top,
          stroke: palette.outline,
        );

        // Màn hình rộng executive.
        _drawMonitor(
          canvas,
          f,
          uCenter: 0.0,
          vBack: -0.68,
          halfSpan: 0.36,
          baseZ: 0.45,
          height: 0.38,
        );
        // Bàn phím & chuột.
        f.box(canvas, -0.24, -0.28, 0.20, -0.10, 0.45, 0.47, palette.metalDark);
        f.box(canvas, 0.26, -0.24, 0.36, -0.12, 0.45, 0.47, palette.metalLight);

        // Bộ hồ sơ, bảng tên và vật trang trí executive theo biến thể.
        f.box(
          canvas,
          -0.82,
          -0.46,
          -0.52,
          -0.06,
          0.45,
          0.49,
          _flatMat(palette.paper),
        );
        f.box(canvas, -0.78, -0.40, -0.56, -0.12, 0.49, 0.52, leather);
        f.box(
          canvas,
          0.54,
          -0.78,
          0.82,
          -0.56,
          0.45,
          0.51,
          palette.metalLight,
        ); // Hộp tài liệu / bảng tên.
        if (f.variant == 1) {
          // Đèn bàn nhỏ góc phải.
          f.cylinder(
            canvas,
            0.74,
            -0.22,
            0.07,
            0.07,
            0.45,
            0.48,
            palette.metalDark,
          );
          f.line(
            canvas,
            0.74,
            -0.22,
            0.48,
            0.70,
            -0.24,
            0.72,
            palette.metalLight.top,
            width: 1.5,
          );
          f.cylinder(
            canvas,
            0.68,
            -0.24,
            0.09,
            0.09,
            0.68,
            0.77,
            palette.woodLight,
            topScale: 0.65,
          );
        } else {
          // Cốc sứ & ống bút.
          f.cylinder(
            canvas,
            0.70,
            -0.20,
            0.06,
            0.06,
            0.45,
            0.55,
            palette.terracotta,
          );
          f.cylinder(
            canvas,
            0.56,
            -0.12,
            0.05,
            0.05,
            0.45,
            0.52,
            palette.plasticLight,
          );
        }
      }),
      _Part(f.rect(-0.30, 0.26, 0.30, 0.90), () {
        _drawIntegratedChair(
          canvas,
          f,
          uCenter: 0,
          vCenter: 0.58,
          halfU: 0.26,
          halfV: 0.28,
          backOnPositiveV: true,
          fabric: leather,
          highBack: true,
        );
      }),
    ]);
  }

  void _paintCubiclePanel(Canvas canvas, _LocalFrame f) {
    final fabric = palette.fabricFor(f.variant);
    f.shadowRect(canvas, -0.96, -0.90, 0.96, 0.90);

    // Chân đế kim loại.
    f.box(canvas, -0.96, -0.80, 0.96, 0.80, 0.0, 0.07, palette.metalDark);
    // Thân vách bọc nỉ tiêu âm.
    f.box(canvas, -0.94, -0.64, 0.94, 0.64, 0.07, 0.68, fabric);
    // Thanh ngang kim loại giữa.
    f.box(canvas, -0.95, -0.70, 0.95, 0.70, 0.68, 0.73, palette.metalLight);
    // Dải kính mờ trên cùng.
    final glassMat = IsoMaterial(
      top: palette.glassHighlight,
      left: palette.glassFill,
      right: palette.glassFill,
    );
    f.box(canvas, -0.90, -0.45, 0.90, 0.45, 0.73, 0.92, glassMat);
    // Nẹp khung hai bên và đỉnh vách.
    f.box(canvas, -0.96, -0.72, -0.88, 0.72, 0.07, 0.96, palette.metalLight);
    f.box(canvas, 0.88, -0.72, 0.96, 0.72, 0.07, 0.96, palette.metalLight);
    f.box(canvas, -0.96, -0.72, 0.96, 0.72, 0.92, 0.96, palette.metalLight);

    // Biến thể 2 có giấy ghi chú dán trên mặt vách.
    if (f.variant == 2) {
      f.frontQuad(
        canvas,
        -0.58,
        -0.36,
        0.64,
        0.34,
        0.54,
        palette.bookSpineAt(1),
        stroke: palette.outline,
      );
      f.frontQuad(
        canvas,
        -0.28,
        -0.06,
        0.64,
        0.38,
        0.58,
        palette.bookSpineAt(2),
        stroke: palette.outline,
      );
      f.frontQuad(
        canvas,
        0.14,
        0.36,
        0.64,
        0.32,
        0.52,
        palette.bookSpineAt(6),
        stroke: palette.outline,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 2. BÀN HỌP, GHẾ VĂN PHÒNG, BÀN TRÒN
  // ---------------------------------------------------------------------------

  void _paintMeetingTable(Canvas canvas, _LocalFrame f) {
    final wood = f.woodForVariant();
    final chairFabric = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.84, -0.50, 0.84, 0.50);

    final parts = <_Part>[
      // 3 ghế phía sau (-v).
      for (final u in const [-0.52, 0.0, 0.52])
        _Part(f.rect(u - 0.11, -0.94, u + 0.11, -0.54), () {
          _drawIntegratedChair(
            canvas,
            f,
            uCenter: u,
            vCenter: -0.74,
            halfU: 0.10,
            halfV: 0.18,
            backOnPositiveV: false,
            fabric: chairFabric,
            highBack: false,
          );
        }),
      // 3 ghế phía trước (+v).
      for (final u in const [-0.52, 0.0, 0.52])
        _Part(f.rect(u - 0.11, 0.54, u + 0.11, 0.94), () {
          _drawIntegratedChair(
            canvas,
            f,
            uCenter: u,
            vCenter: 0.74,
            halfU: 0.10,
            halfV: 0.18,
            backOnPositiveV: true,
            fabric: chairFabric,
            highBack: false,
          );
        }),
      // 2 ghế hai đầu bàn (-u và +u).
      _Part(f.rect(-0.96, -0.24, -0.84, 0.24), () {
        f.box(canvas, -0.95, -0.22, -0.85, 0.22, 0.0, 0.26, palette.metalDark);
        f.box(canvas, -0.95, -0.20, -0.85, 0.20, 0.24, 0.30, chairFabric);
        f.box(canvas, -0.96, -0.20, -0.91, 0.20, 0.30, 0.62, chairFabric);
      }),
      _Part(f.rect(0.84, -0.24, 0.96, 0.24), () {
        f.box(canvas, 0.85, -0.22, 0.95, 0.22, 0.0, 0.26, palette.metalDark);
        f.box(canvas, 0.85, -0.20, 0.95, 0.20, 0.24, 0.30, chairFabric);
        f.box(canvas, 0.91, -0.20, 0.96, 0.20, 0.30, 0.62, chairFabric);
      }),
      // Thân bàn họp dài ở giữa.
      _Part(f.rect(-0.82, -0.48, 0.82, 0.48), () {
        // Hai trụ chân bàn vững chắc.
        f.box(canvas, -0.62, -0.28, -0.44, 0.28, 0.0, 0.35, palette.metalDark);
        f.box(canvas, 0.44, -0.28, 0.62, 0.28, 0.0, 0.35, palette.metalDark);
        f.box(canvas, -0.44, -0.08, 0.44, 0.08, 0.14, 0.22, palette.metalLight);
        // Mặt bàn dài.
        f.box(canvas, -0.82, -0.48, 0.82, 0.48, 0.35, 0.42, wood);
        // Hộp ổ điện âm mặt bàn ở chính giữa.
        f.topQuad(
          canvas,
          -0.48,
          -0.09,
          0.48,
          0.09,
          0.425,
          palette.metalDark.top,
          stroke: palette.outline,
        );
        // Loa hội nghị ở tâm bàn.
        f.cylinder(canvas, 0, 0, 0.07, 0.12, 0.42, 0.46, palette.metalDark);
        // Laptop / sổ họp rải đều trên mặt bàn.
        f.box(
          canvas,
          -0.58,
          -0.36,
          -0.40,
          -0.18,
          0.42,
          0.44,
          palette.metalLight,
        );
        f.box(
          canvas,
          0.40,
          0.18,
          0.58,
          0.36,
          0.42,
          0.44,
          _flatMat(palette.paper),
        );
        if (f.variant != 2) {
          f.box(
            canvas,
            -0.10,
            0.18,
            0.10,
            0.38,
            0.42,
            0.44,
            _flatMat(palette.paper),
          );
        }
        if (f.variant == 1) {
          // Bình nước & ly giữa bàn.
          f.cylinder(
            canvas,
            0.24,
            -0.02,
            0.04,
            0.06,
            0.42,
            0.56,
            _flatMat(palette.waterTint),
          );
        }
      }),
    ];

    f.drawSorted(canvas, parts);
  }

  void _paintOfficeChair(Canvas canvas, _LocalFrame f) {
    final fabric = palette.fabricFor(f.variant);
    f.shadowEllipse(canvas, 0, 0, 0.86, 0.86);

    // Chân xoay 5 cánh.
    for (var i = 0; i < 5; i++) {
      final a = (i / 5) * math.pi * 2;
      f.line(
        canvas,
        0,
        0,
        0.05,
        0.74 * math.cos(a),
        0.74 * math.sin(a),
        0.02,
        palette.metalDark.right,
        width: 1.6,
      );
    }
    // Trụ hơi giữa.
    f.cylinder(canvas, 0, 0, 0.16, 0.16, 0.04, 0.26, palette.metalDark);

    // Sắp xếp đệm ngồi, tựa lưng và 2 tay vịn theo chiều sâu.
    f.drawSorted(canvas, [
      _Part(f.rect(-0.84, -0.74, -0.66, 0.64), () {
        f.box(canvas, -0.84, -0.50, -0.66, 0.54, 0.28, 0.46, palette.metalDark);
      }),
      _Part(f.rect(0.66, -0.74, 0.84, 0.64), () {
        f.box(canvas, 0.66, -0.50, 0.84, 0.54, 0.28, 0.46, palette.metalDark);
      }),
      _Part(f.rect(-0.66, -0.82, 0.66, -0.50), () {
        f.box(canvas, -0.66, -0.82, 0.66, -0.50, 0.28, 0.72, fabric);
        // Thanh sống lưng phía sau.
        f.backQuad(
          canvas,
          -0.18,
          0.18,
          -0.82,
          0.26,
          0.62,
          palette.metalDark.left,
        );
      }),
      _Part(f.rect(-0.66, -0.50, 0.66, 0.72), () {
        f.box(canvas, -0.66, -0.50, 0.66, 0.72, 0.24, 0.34, fabric);
      }),
    ]);
  }

  void _paintRoundTable(Canvas canvas, _LocalFrame f) {
    final topMat = f.variant == 2 ? palette.plasticLight : f.woodForVariant();
    final stoolMat = palette.fabricFor(f.variant);

    f.shadowEllipse(canvas, 0, 0, 0.72, 0.72);

    final stoolCount = f.variant == 2 ? 4 : 2;
    final stoolAngles = stoolCount == 4
        ? const [0.0, math.pi / 2, math.pi, 3 * math.pi / 2]
        : const [-math.pi / 2, math.pi / 2];

    final parts = <_Part>[
      // Thân bàn tròn ở tâm.
      _Part(f.rect(-0.52, -0.52, 0.52, 0.52), () {
        f.cylinder(canvas, 0, 0, 0.30, 0.30, 0.0, 0.04, palette.metalDark);
        f.cylinder(canvas, 0, 0, 0.09, 0.09, 0.04, 0.38, palette.metalDark);
        f.cylinder(canvas, 0, 0, 0.52, 0.52, 0.38, 0.44, topMat);
        // Chi tiết tách cà phê / đĩa bánh trên mặt bàn.
        f.cylinder(
          canvas,
          -0.16,
          -0.10,
          0.08,
          0.08,
          0.44,
          0.52,
          palette.plasticLight,
        );
        f.cylinder(
          canvas,
          0.16,
          0.12,
          0.08,
          0.08,
          0.44,
          0.52,
          palette.terracotta,
        );
        if (f.variant == 1) {
          f.cylinder(canvas, 0, 0, 0.07, 0.07, 0.44, 0.54, palette.terracotta);
          f.orb(canvas, 0, 0, 0.60, 0.10, 0.10, 0.08, palette.foliage[0]);
        }
      }),
      // Ghế đẩu nhỏ xung quanh bàn, nằm gọn trong footprint.
      for (final a in stoolAngles)
        _Part(
          f.rect(
            0.70 * math.cos(a) - 0.18,
            0.70 * math.sin(a) - 0.18,
            0.70 * math.cos(a) + 0.18,
            0.70 * math.sin(a) + 0.18,
          ),
          () {
            final su = 0.70 * math.cos(a);
            final sv = 0.70 * math.sin(a);
            f.cylinder(
              canvas,
              su,
              sv,
              0.06,
              0.06,
              0.0,
              0.24,
              palette.metalDark,
            );
            f.cylinder(canvas, su, sv, 0.18, 0.18, 0.24, 0.30, stoolMat);
          },
        ),
    ];

    f.drawSorted(canvas, parts);
  }

  // ---------------------------------------------------------------------------
  // 3. SOFA, GHẾ BÀNH, BÀN TRÀ, QUẦY LỄ TÂN
  // ---------------------------------------------------------------------------

  void _paintSofa(Canvas canvas, _LocalFrame f) {
    final fabric = palette.fabricFor(f.variant);
    final pillowColor = palette.bookSpineAt(f.variant * 2 + 1);
    final pillowColor2 = palette.bookSpineAt(f.variant * 2 + 4);

    f.shadowRect(canvas, -0.95, -0.90, 0.95, 0.90);

    // 4 chân gỗ ngắn.
    f.box(canvas, -0.90, -0.84, -0.82, -0.72, 0.0, 0.07, palette.woodDark);
    f.box(canvas, 0.82, -0.84, 0.90, -0.72, 0.0, 0.07, palette.woodDark);
    f.box(canvas, -0.90, 0.72, -0.82, 0.84, 0.0, 0.07, palette.woodDark);
    f.box(canvas, 0.82, 0.72, 0.90, 0.84, 0.0, 0.07, palette.woodDark);

    // Khung đế sofa.
    f.box(canvas, -0.94, -0.88, 0.94, 0.88, 0.07, 0.17, palette.woodDark);

    // Sắp xếp 4 khối không giao nhau: tay trái, tựa lưng, đệm ngồi 3 múi, tay phải.
    f.drawSorted(canvas, [
      _Part(f.rect(-0.94, -0.88, -0.76, 0.88), () {
        f.box(canvas, -0.94, -0.88, -0.76, 0.88, 0.17, 0.44, fabric);
      }),
      _Part(f.rect(0.76, -0.88, 0.94, 0.88), () {
        f.box(canvas, 0.76, -0.88, 0.94, 0.88, 0.17, 0.44, fabric);
      }),
      _Part(f.rect(-0.76, -0.88, 0.76, -0.46), () {
        f.box(canvas, -0.76, -0.88, 0.76, -0.46, 0.17, 0.62, fabric);
        // Đường chia 3 gối tựa.
        f.frontLine(
          canvas,
          -0.25,
          -0.25,
          -0.46,
          0.30,
          palette.outline,
          width: 0.9,
        );
        f.frontLine(
          canvas,
          0.25,
          0.25,
          -0.46,
          0.30,
          palette.outline,
          width: 0.9,
        );
        f.line(
          canvas,
          -0.25,
          -0.46,
          0.30,
          -0.25,
          -0.46,
          0.60,
          palette.outline,
          width: 0.8,
        );
        f.line(
          canvas,
          0.25,
          -0.46,
          0.30,
          0.25,
          -0.46,
          0.60,
          palette.outline,
          width: 0.8,
        );
      }),
      _Part(f.rect(-0.76, -0.46, 0.76, 0.88), () {
        // 3 múi đệm ngồi êm ái.
        f.box(canvas, -0.76, -0.46, -0.26, 0.88, 0.17, 0.31, fabric);
        f.box(canvas, -0.25, -0.46, 0.25, 0.88, 0.17, 0.31, fabric);
        f.box(canvas, 0.26, -0.46, 0.76, 0.88, 0.17, 0.31, fabric);
        // Hai gối tựa trang trí ở góc sofa.
        f.box(
          canvas,
          -0.72,
          -0.42,
          -0.48,
          -0.02,
          0.31,
          0.48,
          _shadeSimple(pillowColor),
        );
        f.box(
          canvas,
          0.48,
          -0.42,
          0.72,
          -0.02,
          0.31,
          0.48,
          _shadeSimple(pillowColor2),
        );
      }),
    ]);
  }

  void _paintArmchair(Canvas canvas, _LocalFrame f) {
    final fabric = palette.fabricFor(f.variant + 1);
    final pillow = palette.bookSpineAt(f.variant * 3 + 2);

    f.shadowRect(canvas, -0.92, -0.90, 0.92, 0.90);

    // 4 chân gỗ.
    f.box(canvas, -0.84, -0.82, -0.68, -0.66, 0.0, 0.08, palette.woodDark);
    f.box(canvas, 0.68, -0.82, 0.84, -0.66, 0.0, 0.08, palette.woodDark);
    f.box(canvas, -0.84, 0.66, -0.68, 0.82, 0.0, 0.08, palette.woodDark);
    f.box(canvas, 0.68, 0.66, 0.84, 0.82, 0.0, 0.08, palette.woodDark);
    f.box(canvas, -0.90, -0.88, 0.90, 0.88, 0.08, 0.18, palette.woodDark);

    f.drawSorted(canvas, [
      _Part(f.rect(-0.90, -0.88, -0.60, 0.88), () {
        f.box(canvas, -0.90, -0.88, -0.60, 0.88, 0.18, 0.46, fabric);
      }),
      _Part(f.rect(0.60, -0.88, 0.90, 0.88), () {
        f.box(canvas, 0.60, -0.88, 0.90, 0.88, 0.18, 0.46, fabric);
      }),
      _Part(f.rect(-0.60, -0.88, 0.60, -0.44), () {
        f.box(canvas, -0.60, -0.88, 0.60, -0.44, 0.18, 0.64, fabric);
      }),
      _Part(f.rect(-0.60, -0.44, 0.60, 0.88), () {
        f.box(canvas, -0.60, -0.44, 0.60, 0.88, 0.18, 0.33, fabric);
        if (f.variant != 0) {
          f.box(
            canvas,
            -0.34,
            -0.40,
            0.34,
            -0.06,
            0.33,
            0.49,
            _shadeSimple(pillow),
          );
        }
      }),
    ]);
  }

  void _paintCoffeeTable(Canvas canvas, _LocalFrame f) {
    final wood = f.woodForVariant();
    f.shadowRect(canvas, -0.92, -0.88, 0.92, 0.88);

    // 4 chân thon.
    f.box(canvas, -0.86, -0.80, -0.74, -0.66, 0.0, 0.22, palette.metalDark);
    f.box(canvas, 0.74, -0.80, 0.86, -0.66, 0.0, 0.22, palette.metalDark);
    f.box(canvas, -0.86, 0.66, -0.74, 0.80, 0.0, 0.22, palette.metalDark);
    f.box(canvas, 0.74, 0.66, 0.86, 0.80, 0.0, 0.22, palette.metalDark);
    // Kệ để tạp chí phía dưới.
    f.box(canvas, -0.80, -0.72, 0.80, 0.72, 0.08, 0.11, wood);
    // Mặt bàn trà.
    f.box(canvas, -0.92, -0.86, 0.92, 0.86, 0.21, 0.26, wood);

    if (f.variant == 1) {
      // Ô kính trang trí âm mặt bàn + sách nghệ thuật.
      f.topQuad(
        canvas,
        -0.72,
        -0.62,
        0.72,
        0.62,
        0.265,
        palette.glassFill,
        stroke: palette.outline,
      );
      f.box(
        canvas,
        -0.34,
        -0.30,
        0.22,
        0.28,
        0.265,
        0.30,
        palette.fabricFor(0),
      );
    } else if (f.variant == 2) {
      // Khay trà & chậu sen đá nhỏ.
      f.box(canvas, -0.58, -0.42, 0.14, 0.42, 0.26, 0.29, palette.plasticLight);
      f.cylinder(canvas, 0.44, 0.0, 0.14, 0.18, 0.26, 0.35, palette.terracotta);
      f.orb(canvas, 0.44, 0.0, 0.41, 0.18, 0.20, 0.09, palette.foliage[2]);
    } else {
      // Hai tách cà phê + tạp chí.
      f.box(
        canvas,
        -0.66,
        -0.48,
        -0.06,
        0.36,
        0.26,
        0.285,
        _flatMat(palette.paper),
      );
      f.cylinder(
        canvas,
        0.38,
        -0.22,
        0.11,
        0.15,
        0.26,
        0.34,
        palette.plasticLight,
      );
      f.cylinder(
        canvas,
        0.56,
        0.32,
        0.11,
        0.15,
        0.26,
        0.34,
        palette.terracotta,
      );
    }
  }

  void _paintReceptionDesk(Canvas canvas, _LocalFrame f) {
    final wood = f.variant == 1 ? palette.woodDark : palette.woodLight;
    final accent = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.95, -0.90, 0.95, 0.90);

    // Chân thụt (toe-kick).
    f.box(canvas, -0.92, -0.84, 0.92, 0.84, 0.0, 0.07, palette.metalDark);
    // Thân quầy chính.
    f.box(canvas, -0.95, -0.88, 0.95, 0.88, 0.07, 0.54, palette.plasticLight);
    // Đường nẹp sáng ngang trang trí mặt trước.
    f.frontQuad(canvas, -0.88, 0.88, 0.88, 0.24, 0.30, accent.top);
    // Nan gỗ dọc mặt trước quầy lễ tân.
    for (var i = -7; i <= 7; i++) {
      final u = i * 0.11;
      f.frontLine(canvas, u, u, 0.88, 0.10, palette.outline, width: 0.7);
      if (f.isFrontVisible) {
        f.line(
          canvas,
          u,
          0.88,
          0.09,
          u,
          0.88,
          0.52,
          palette.outline,
          width: 0.65,
        );
      }
    }

    // Sắp xếp mặt bàn làm việc phía trong và gờ giao dịch nhô cao phía trước.
    f.drawSorted(canvas, [
      _Part(f.rect(-0.92, -0.86, 0.92, 0.22), () {
        // Mặt bàn lễ tân phía trong.
        f.box(canvas, -0.92, -0.86, 0.92, 0.22, 0.52, 0.57, wood);
        _drawMonitor(
          canvas,
          f,
          uCenter: -0.24,
          vBack: 0.02,
          halfSpan: 0.22,
          baseZ: 0.57,
          height: 0.28,
        );
        f.box(
          canvas,
          0.36,
          -0.58,
          0.74,
          -0.14,
          0.57,
          0.60,
          _flatMat(palette.paper),
        );
      }),
      _Part(f.rect(-0.95, 0.24, 0.95, 0.90), () {
        // Gờ giao dịch nâng cao phía khách.
        f.box(canvas, -0.95, 0.24, 0.95, 0.90, 0.54, 0.72, wood);
        // Lọ hoa hoặc bảng chào ở góc quầy.
        f.cylinder(
          canvas,
          0.72,
          0.56,
          0.07,
          0.14,
          0.72,
          0.86,
          palette.terracotta,
        );
        f.orb(canvas, 0.72, 0.56, 0.94, 0.09, 0.16, 0.10, palette.foliage[0]);
      }),
    ]);
  }

  // ---------------------------------------------------------------------------
  // 4. KỆ SÁCH, TỦ HỒ SƠ, TỦ SERVER, MÁY IN
  // ---------------------------------------------------------------------------

  void _paintBookshelf(Canvas canvas, _LocalFrame f) {
    final wood = f.woodForVariant();
    f.shadowRect(canvas, -0.95, -0.90, 0.95, 0.90);

    // Khung tủ sách cao.
    f.box(canvas, -0.95, -0.90, 0.95, 0.90, 0.0, 1.38, wood);

    if (f.isFrontVisible) {
      // Khoang kệ âm và các hàng gáy sách nhiều màu.
      const shelfBottoms = [0.12, 0.42, 0.72, 1.02];
      const shelfHeight = 0.25;
      for (var row = 0; row < shelfBottoms.length; row++) {
        final z0 = shelfBottoms[row];
        final z1 = z0 + shelfHeight;
        // Nền tối bên trong khoang kệ.
        f.frontQuad(
          canvas,
          -0.88,
          0.88,
          0.90,
          z0,
          z1,
          palette.woodDark.right,
          stroke: palette.outline,
        );

        // Xếp 9–11 quyển sách dọc có chiều cao và màu sắc xác định theo hàng + variant.
        var cursor = -0.84;
        var bookIdx = 0;
        while (cursor < 0.76) {
          final seed = row * 13 + bookIdx * 5 + f.variant * 7;
          final w = 0.11 + (seed % 3) * 0.035;
          final endU = math.min(0.84, cursor + w);
          // Chừa 1 khoảng trống nhỏ làm điểm nhấn cho tự nhiên.
          if ((seed % 7) != 0) {
            final bh = shelfHeight * (0.64 + (seed % 4) * 0.09);
            f.frontQuad(
              canvas,
              cursor,
              endU - 0.015,
              0.90,
              z0 + 0.01,
              z0 + bh,
              palette.bookSpineAt(seed),
              stroke: palette.outline,
            );
          }
          cursor = endU + 0.015;
          bookIdx++;
        }
      }
      // Ván ngang chia tầng kệ.
      for (final z in const [0.10, 0.40, 0.70, 1.00, 1.30]) {
        f.frontLine(canvas, -0.90, 0.90, 0.90, z, wood.top, width: 1.4);
      }
    } else {
      // Mặt lưng tủ gỗ ghép tấm.
      f.backQuad(
        canvas,
        -0.88,
        0.88,
        -0.90,
        0.08,
        1.30,
        wood.right,
        stroke: palette.outline,
      );
      f.line(
        canvas,
        0,
        -0.90,
        0.08,
        0,
        -0.90,
        1.30,
        palette.outline,
        width: 0.8,
      );
    }

    // Biến thể 2 đặt thêm chậu cây nhỏ trên nóc tủ.
    if (f.variant == 2) {
      f.cylinder(
        canvas,
        -0.58,
        0.0,
        0.10,
        0.24,
        1.38,
        1.46,
        palette.terracotta,
      );
      f.orb(canvas, -0.58, 0.0, 1.50, 0.12, 0.26, 0.05, palette.foliage[0]);
    }
  }

  void _paintFilingCabinet(Canvas canvas, _LocalFrame f) {
    final body = f.variant == 1
        ? palette.woodWarm
        : (f.variant == 2 ? palette.plasticLight : palette.plasticGray);
    f.shadowRect(canvas, -0.92, -0.90, 0.92, 0.90);

    // Đế chân & thân tủ hồ sơ 4 ngăn kéo.
    f.box(canvas, -0.90, -0.88, 0.90, 0.88, 0.0, 0.06, palette.metalDark);
    f.box(canvas, -0.92, -0.90, 0.92, 0.90, 0.06, 1.18, body);

    if (f.isFrontVisible) {
      const drawers = 4;
      const startZ = 0.10;
      const stepZ = 0.26;
      for (var i = 0; i < drawers; i++) {
        final z0 = startZ + i * stepZ;
        final z1 = z0 + 0.22;
        f.frontQuad(
          canvas,
          -0.80,
          0.80,
          0.90,
          z0,
          z1,
          body.top,
          stroke: palette.outline,
        );
        // Khe nhãn trắng + tay nắm kim loại.
        f.frontQuad(
          canvas,
          -0.26,
          0.26,
          0.90,
          z0 + 0.12,
          z0 + 0.19,
          palette.paper,
          stroke: palette.outline,
        );
        f.frontLine(
          canvas,
          -0.30,
          0.30,
          0.90,
          z0 + 0.07,
          palette.metalDark.right,
          width: 1.5,
        );
      }
      // Ổ khoá nhỏ góc trên phải.
      f.frontQuad(
        canvas,
        0.62,
        0.74,
        0.90,
        1.07,
        1.13,
        palette.metalDark.right,
      );
    }

    // Khay tài liệu trên nóc ở biến thể 1 và 2.
    if (f.variant != 0) {
      f.box(canvas, -0.62, -0.58, 0.56, 0.52, 1.18, 1.24, palette.metalDark);
      f.box(
        canvas,
        -0.54,
        -0.48,
        0.48,
        0.44,
        1.24,
        1.29,
        _flatMat(palette.paper),
      );
    }
  }

  void _paintServerRack(Canvas canvas, _LocalFrame f) {
    f.shadowRect(canvas, -0.94, -0.92, 0.94, 0.92);

    // Chân tủ & khung thép đen 42U.
    f.box(canvas, -0.92, -0.90, 0.92, 0.90, 0.0, 0.06, palette.metalDark);
    f.box(canvas, -0.94, -0.92, 0.94, 0.92, 0.06, 1.48, palette.metalDark);
    // Lưới tản nhiệt nóc tủ.
    f.topQuad(
      canvas,
      -0.74,
      -0.72,
      0.74,
      0.72,
      1.485,
      palette.plasticGray.right,
      stroke: palette.outline,
    );
    for (var i = -2; i <= 2; i++) {
      final v = i * 0.24;
      f.topLine(canvas, -0.66, v, 0.66, v, 1.49, palette.outline);
    }

    if (f.isFrontVisible) {
      // Khung cửa trước.
      f.frontQuad(
        canvas,
        -0.82,
        0.82,
        0.92,
        0.12,
        1.40,
        palette.screenBezel,
        stroke: palette.outline,
      );
      // 7 tầng server blade có đèn trạng thái LED.
      for (var row = 0; row < 7; row++) {
        final z0 = 0.16 + row * 0.175;
        final z1 = z0 + 0.135;
        f.frontQuad(
          canvas,
          -0.74,
          0.74,
          0.92,
          z0,
          z1,
          palette.plasticGray.right,
          stroke: palette.outline,
        );
        // Lưới khe thông gió bên trái.
        f.frontLine(
          canvas,
          -0.66,
          0.12,
          0.92,
          (z0 + z1) / 2,
          palette.screenBezel,
          width: 1.3,
        );
        // 3 bóng LED màu (xanh lá / xanh dương / cam cảnh báo).
        final ledPattern = (row + f.variant) % 4;
        final c1 = ledPattern == 3 ? palette.ledWarning : palette.ledActive;
        final c2 = ledPattern == 1 ? palette.ledInfo : palette.ledActive;
        final c3 = (row == 2 && f.variant == 2)
            ? palette.ledError
            : palette.ledInfo;
        f.frontQuad(canvas, 0.28, 0.38, 0.92, z0 + 0.04, z1 - 0.04, c1);
        f.frontQuad(canvas, 0.44, 0.54, 0.92, z0 + 0.04, z1 - 0.04, c2);
        f.frontQuad(canvas, 0.60, 0.68, 0.92, z0 + 0.04, z1 - 0.04, c3);
      }
    } else {
      // Quạt hút gió mặt sau.
      f.backQuad(
        canvas,
        -0.74,
        0.74,
        -0.92,
        0.16,
        1.36,
        palette.screenBezel,
        stroke: palette.outline,
      );
      for (var row = 0; row < 4; row++) {
        final z = 0.30 + row * 0.28;
        f.backLine(
          canvas,
          -0.62,
          0.62,
          -0.92,
          z,
          palette.metalLight.left,
          width: 1.2,
        );
      }
    }
  }

  void _paintPrinter(Canvas canvas, _LocalFrame f) {
    final casing = f.variant == 2 ? palette.plasticGray : palette.plasticLight;
    f.shadowRect(canvas, -0.92, -0.90, 0.92, 0.90);

    // Tủ đựng giấy phía dưới có 2 khay giấy.
    f.box(canvas, -0.88, -0.84, 0.88, 0.84, 0.0, 0.48, palette.plasticGray);
    f.frontQuad(
      canvas,
      -0.74,
      0.74,
      0.84,
      0.06,
      0.22,
      casing.top,
      stroke: palette.outline,
    );
    f.frontQuad(
      canvas,
      -0.74,
      0.74,
      0.84,
      0.26,
      0.42,
      casing.top,
      stroke: palette.outline,
    );
    f.frontLine(
      canvas,
      -0.24,
      0.24,
      0.84,
      0.14,
      palette.metalDark.right,
      width: 1.3,
    );
    f.frontLine(
      canvas,
      -0.24,
      0.24,
      0.84,
      0.34,
      palette.metalDark.right,
      width: 1.3,
    );

    // Khối máy in trung tâm & khe ra giấy có tờ giấy trắng.
    f.box(canvas, -0.92, -0.88, 0.92, 0.88, 0.48, 0.76, casing);
    f.frontQuad(
      canvas,
      -0.72,
      0.38,
      0.88,
      0.56,
      0.69,
      palette.screenBezel,
      stroke: palette.outline,
    );
    // Tờ giấy đang nhô ra ở khe ra giấy.
    f.frontQuad(
      canvas,
      -0.58,
      0.24,
      0.88,
      0.58,
      0.64,
      palette.paper,
      stroke: palette.outline,
    );
    // Bảng điều khiển cảm ứng nhỏ bên phải.
    f.frontQuad(
      canvas,
      0.46,
      0.82,
      0.88,
      0.58,
      0.71,
      palette.screenGlow,
      stroke: palette.outline,
    );

    // Nắp máy scan & bộ nạp bản gốc tự động (ADF) phía trên.
    f.box(canvas, -0.90, -0.86, 0.90, 0.86, 0.76, 0.84, palette.plasticGray);
    f.box(canvas, -0.78, -0.76, 0.76, 0.34, 0.84, 0.94, casing);
    if (f.variant != 0) {
      // Xấp giấy đặt sẵn trên khay nạp trên cùng.
      f.box(
        canvas,
        -0.54,
        -0.52,
        0.46,
        0.16,
        0.94,
        0.98,
        _flatMat(palette.paper),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 5. MÁY BÁN NƯỚC, TỦ LẠNH, QUẦY BẾP, BÌNH NƯỚC
  // ---------------------------------------------------------------------------

  void _paintVendingMachine(Canvas canvas, _LocalFrame f) {
    final shellColor = switch (f.variant) {
      1 => palette.ledError,
      2 => palette.ledActive,
      _ => palette.ledInfo,
    };
    final shell = _shadeSimple(shellColor);

    f.shadowRect(canvas, -0.94, -0.90, 0.94, 0.90);

    // Thân máy bán nước cao.
    f.box(canvas, -0.92, -0.88, 0.92, 0.88, 0.0, 0.06, palette.metalDark);
    f.box(canvas, -0.94, -0.90, 0.94, 0.90, 0.06, 1.46, shell);

    if (f.isFrontVisible) {
      // Khung trưng bày bên trái chứa 4 hàng lon nước.
      f.frontQuad(
        canvas,
        -0.82,
        0.34,
        0.90,
        0.38,
        1.34,
        palette.screenBezel,
        stroke: palette.outline,
      );
      for (var row = 0; row < 4; row++) {
        final z0 = 0.42 + row * 0.22;
        final z1 = z0 + 0.14;
        for (var col = 0; col < 5; col++) {
          final u0 = -0.76 + col * 0.21;
          final u1 = u0 + 0.15;
          f.frontQuad(
            canvas,
            u0,
            u1,
            0.90,
            z0,
            z1,
            palette.bookSpineAt(row * 3 + col + f.variant),
            stroke: palette.outline,
          );
        }
        // Thanh kệ đỡ lon.
        f.frontLine(
          canvas,
          -0.80,
          0.32,
          0.90,
          z0 - 0.01,
          palette.metalLight.top,
          width: 1.0,
        );
      }
      // Lớp kính & vệt phản chiếu chéo phủ cửa trưng bày.
      f.frontQuad(
        canvas,
        -0.82,
        0.34,
        0.90,
        0.38,
        1.34,
        palette.glassFill,
        stroke: palette.outline,
      );
      f.line(
        canvas,
        -0.70,
        0.90,
        1.24,
        -0.22,
        0.90,
        0.52,
        palette.glassHighlight,
        width: 1.5,
      );

      // Cột điều khiển chọn món bên phải.
      f.frontQuad(
        canvas,
        0.42,
        0.84,
        0.90,
        0.48,
        1.28,
        palette.metalDark.left,
        stroke: palette.outline,
      );
      f.frontQuad(canvas, 0.48, 0.78, 0.90, 1.04, 1.20, palette.screenGlow);
      f.frontQuad(
        canvas,
        0.48,
        0.78,
        0.90,
        0.72,
        0.96,
        palette.plasticLight.top,
        stroke: palette.outline,
      );
      f.frontQuad(canvas, 0.56, 0.70, 0.90, 0.54, 0.64, palette.metalLight.top);

      // Cửa lấy nước phía dưới.
      f.frontQuad(
        canvas,
        -0.78,
        0.30,
        0.90,
        0.12,
        0.30,
        palette.metalDark.right,
        stroke: palette.outline,
      );
    }
  }

  void _paintFridge(Canvas canvas, _LocalFrame f) {
    final body = f.variant == 1 ? palette.plasticLight : palette.metalLight;
    f.shadowRect(canvas, -0.94, -0.92, 0.94, 0.92);

    f.box(canvas, -0.90, -0.88, 0.90, 0.88, 0.0, 0.05, palette.metalDark);
    f.box(canvas, -0.94, -0.92, 0.94, 0.92, 0.05, 1.46, body);

    if (f.isFrontVisible) {
      // Khe chia ngăn mát trên & ngăn đá dưới.
      f.frontLine(
        canvas,
        -0.92,
        0.92,
        0.92,
        0.52,
        palette.metalDark.right,
        width: 1.6,
      );
      // Tay nắm cửa dọc bên trái.
      f.frontQuad(
        canvas,
        -0.78,
        -0.68,
        0.92,
        0.60,
        1.32,
        palette.metalDark.top,
        stroke: palette.outline,
      );
      f.frontQuad(
        canvas,
        -0.78,
        -0.68,
        0.92,
        0.14,
        0.44,
        palette.metalDark.top,
        stroke: palette.outline,
      );

      // Biến thể 0/2 có khay lấy nước lạnh & ghi chú nam châm.
      if (f.variant != 1) {
        f.frontQuad(
          canvas,
          -0.18,
          0.44,
          0.92,
          0.82,
          1.14,
          palette.screenBezel,
          stroke: palette.outline,
        );
        f.frontQuad(canvas, -0.10, 0.36, 0.92, 1.06, 1.12, palette.screenGlow);
      }
      if (f.variant == 2) {
        f.frontQuad(
          canvas,
          0.52,
          0.78,
          0.92,
          1.16,
          1.30,
          palette.bookSpineAt(1),
          stroke: palette.outline,
        );
        f.frontQuad(
          canvas,
          0.56,
          0.80,
          0.92,
          0.96,
          1.08,
          palette.bookSpineAt(2),
          stroke: palette.outline,
        );
      }
    }
  }

  void _paintKitchenCounter(Canvas canvas, _LocalFrame f) {
    final cabinet = f.variant == 1 ? palette.woodLight : palette.plasticLight;
    final topMat = f.variant == 2 ? palette.woodWarm : palette.plasticGray;

    f.shadowRect(canvas, -0.96, -0.92, 0.96, 0.92);

    // Chân thụt + khối tủ bếp dưới.
    f.box(canvas, -0.94, -0.84, 0.94, 0.84, 0.0, 0.08, palette.metalDark);
    f.box(canvas, -0.96, -0.90, 0.96, 0.90, 0.08, 0.62, cabinet);

    // 4 cánh tủ mặt trước.
    if (f.isFrontVisible) {
      for (var i = 0; i < 4; i++) {
        final u0 = -0.90 + i * 0.455;
        final u1 = u0 + 0.42;
        f.frontQuad(
          canvas,
          u0,
          u1,
          0.90,
          0.12,
          0.58,
          cabinet.top,
          stroke: palette.outline,
        );
        f.frontLine(
          canvas,
          u0 + 0.14,
          u1 - 0.14,
          0.90,
          0.50,
          palette.metalDark.right,
          width: 1.3,
        );
      }
    }

    // Mặt bàn bếp & tấm chắn tường sau (backsplash).
    f.box(canvas, -0.96, -0.92, 0.96, 0.92, 0.62, 0.68, topMat);
    f.box(canvas, -0.96, -0.92, 0.96, -0.78, 0.68, 0.86, palette.plasticLight);

    // Bồn rửa inox bên trái + vòi cong.
    f.topQuad(
      canvas,
      -0.84,
      -0.54,
      -0.34,
      0.64,
      0.685,
      palette.metalLight.right,
      stroke: palette.outline,
    );
    f.topQuad(canvas, -0.78, -0.40, -0.40, 0.50, 0.688, palette.waterTint);
    f.line(
      canvas,
      -0.59,
      -0.68,
      0.68,
      -0.59,
      -0.68,
      0.90,
      palette.metalLight.top,
      width: 1.6,
    );
    f.line(
      canvas,
      -0.59,
      -0.68,
      0.90,
      -0.59,
      -0.26,
      0.86,
      palette.metalLight.top,
      width: 1.6,
    );

    // Lò vi sóng ở giữa (biến thể 0/1) hoặc khay cốc (biến thể 2).
    if (f.variant != 2) {
      f.box(canvas, -0.18, -0.66, 0.34, 0.44, 0.68, 0.96, palette.metalDark);
      f.frontQuad(
        canvas,
        -0.14,
        0.18,
        0.44,
        0.72,
        0.92,
        palette.glassFill,
        stroke: palette.outline,
      );
      f.frontQuad(canvas, 0.22, 0.30, 0.44, 0.82, 0.90, palette.ledActive);
    } else {
      f.cylinder(
        canvas,
        -0.06,
        0.0,
        0.07,
        0.22,
        0.68,
        0.80,
        palette.terracotta,
      );
      f.cylinder(
        canvas,
        0.14,
        0.06,
        0.07,
        0.22,
        0.68,
        0.80,
        palette.plasticLight,
      );
    }

    // Máy pha cà phê espresso bên phải.
    f.box(canvas, 0.52, -0.64, 0.88, 0.50, 0.68, 1.02, palette.metalDark);
    f.frontQuad(canvas, 0.58, 0.82, 0.50, 0.72, 0.90, palette.screenBezel);
    f.cylinder(canvas, 0.70, 0.10, 0.06, 0.16, 0.70, 0.84, palette.terracotta);
  }

  void _paintWaterCooler(Canvas canvas, _LocalFrame f) {
    f.shadowRect(canvas, -0.88, -0.88, 0.88, 0.88);

    // Thân máy lọc nước.
    f.box(canvas, -0.86, -0.86, 0.86, 0.86, 0.0, 0.76, palette.plasticLight);
    if (f.isFrontVisible) {
      // Hốc lấy nước + 2 vòi nóng/lạnh.
      f.frontQuad(
        canvas,
        -0.62,
        0.62,
        0.86,
        0.46,
        0.70,
        palette.plasticGray.right,
        stroke: palette.outline,
      );
      f.frontQuad(canvas, -0.34, -0.14, 0.86, 0.60, 0.68, palette.ledError);
      f.frontQuad(canvas, 0.14, 0.34, 0.86, 0.60, 0.68, palette.ledInfo);
      f.frontLine(
        canvas,
        -0.54,
        0.54,
        0.86,
        0.48,
        palette.metalDark.right,
        width: 1.3,
      );
    }
    // Cổ bình & bình nước trụ trong màu xanh mát.
    f.cylinder(canvas, 0, 0, 0.44, 0.44, 0.76, 0.82, palette.plasticGray);
    final waterMat = IsoMaterial(
      top: palette.waterTint,
      left: palette.waterTint,
      right: palette.highContrast
          ? palette.waterTint
          : Color.lerp(palette.waterTint, palette.ledInfo, 0.25)!,
    );
    f.cylinder(canvas, 0, 0, 0.68, 0.68, 0.82, 1.24, waterMat, topScale: 0.92);
    // Đáy bình úp ngược trên cùng.
    f.cylinder(canvas, 0, 0, 0.56, 0.56, 1.24, 1.28, palette.plasticLight);
  }

  // ---------------------------------------------------------------------------
  // 6. CÂY CẢNH, ĐÈN SÀN, THẢM, ĐỒNG HỒ, BẢNG TRẮNG
  // ---------------------------------------------------------------------------

  void _paintPlantLarge(Canvas canvas, _LocalFrame f) {
    final potMat = switch (f.variant) {
      1 => palette.plasticLight,
      2 => palette.plasticGray,
      _ => palette.terracotta,
    };
    final leafA = palette.foliageFor(f.variant);
    final leafB = palette.foliageFor(f.variant + 1);
    final leafC = palette.foliageFor(f.variant + 2);

    f.shadowEllipse(canvas, 0, 0, 0.84, 0.84);

    // Chậu cây hình trụ vát + lớp đất.
    f.cylinder(canvas, 0, 0, 0.54, 0.54, 0.0, 0.36, potMat, topScale: 1.22);
    f.ellipse(canvas, 0, 0, 0.56, 0.56, 0.365, palette.soil.top);

    // Thân gỗ chính & 2 nhánh phụ.
    f.cylinder(
      canvas,
      0,
      0,
      0.11,
      0.11,
      0.36,
      0.88,
      palette.woodDark,
      topScale: 0.72,
    );
    f.line(
      canvas,
      0,
      0,
      0.66,
      -0.34,
      0.18,
      0.96,
      palette.woodDark.right,
      width: 1.6,
    );
    f.line(
      canvas,
      0,
      0,
      0.72,
      0.32,
      -0.22,
      1.02,
      palette.woodDark.right,
      width: 1.6,
    );

    // Tán lá nhiều tầng (3 kiểu dáng theo biến thể, luôn nằm gọn trong [-0.94, 0.94] và z <= 1.48).
    if (f.variant == 1) {
      // Kiểu cây cọ / thiết mộc lan xếp tầng.
      f.orb(canvas, -0.36, 0.24, 0.84, 0.42, 0.42, 0.16, leafB);
      f.orb(canvas, 0.36, -0.24, 0.88, 0.42, 0.42, 0.16, leafB);
      f.orb(canvas, 0.28, 0.30, 0.98, 0.40, 0.40, 0.16, leafA);
      f.orb(canvas, -0.26, -0.28, 1.06, 0.40, 0.40, 0.16, leafA);
      f.orb(canvas, 0.0, 0.0, 1.24, 0.48, 0.48, 0.20, leafC);
    } else if (f.variant == 2) {
      // Kiểu tán tròn đôi cắt tỉa gọn.
      f.orb(canvas, -0.26, 0.22, 0.86, 0.46, 0.46, 0.24, leafB);
      f.orb(canvas, 0.28, -0.18, 1.06, 0.44, 0.44, 0.22, leafA);
      f.orb(canvas, -0.06, -0.04, 1.24, 0.40, 0.40, 0.20, leafC);
    } else {
      // Kiểu tán rậm đa lớp (bàng Singapore / đa búp đỏ).
      f.orb(canvas, -0.36, -0.18, 0.88, 0.44, 0.44, 0.22, leafB);
      f.orb(canvas, 0.36, 0.18, 0.86, 0.44, 0.44, 0.22, leafB);
      f.orb(canvas, -0.24, 0.34, 1.02, 0.42, 0.42, 0.22, leafA);
      f.orb(canvas, 0.26, -0.32, 1.06, 0.42, 0.42, 0.22, leafA);
      f.orb(canvas, 0.0, 0.0, 1.22, 0.46, 0.46, 0.24, leafC);
    }
  }

  void _paintPlantSmall(Canvas canvas, _LocalFrame f) {
    final potMat = f.variant == 1 ? palette.plasticLight : palette.terracotta;
    final leafA = palette.foliageFor(f.variant);
    final leafB = palette.foliageFor(f.variant + 2);

    f.shadowEllipse(canvas, 0, 0, 0.84, 0.84);
    f.cylinder(canvas, 0, 0, 0.56, 0.56, 0.0, 0.26, potMat, topScale: 1.20);
    f.ellipse(canvas, 0, 0, 0.58, 0.58, 0.265, palette.soil.top);

    // Cụm lá nhỏ gọn rậm rạp.
    f.orb(canvas, -0.34, 0.16, 0.38, 0.42, 0.42, 0.14, leafA);
    f.orb(canvas, 0.34, -0.16, 0.40, 0.42, 0.42, 0.14, leafA);
    f.orb(canvas, 0.18, 0.32, 0.44, 0.38, 0.38, 0.14, leafB);
    f.orb(canvas, 0.0, 0.0, 0.52, 0.44, 0.44, 0.16, leafB);
  }

  void _paintFloorLamp(Canvas canvas, _LocalFrame f) {
    final shade = switch (f.variant) {
      1 => palette.fabricFor(1),
      2 => palette.fabricFor(0),
      _ => palette.plasticLight,
    };

    f.shadowEllipse(canvas, 0, 0, 0.88, 0.88);
    // Đế tròn nặng + thân trụ mảnh cao.
    f.cylinder(canvas, 0, 0, 0.78, 0.78, 0.0, 0.05, palette.metalDark);
    f.cylinder(canvas, 0, 0, 0.14, 0.14, 0.05, 1.16, palette.metalLight);
    // Chụp đèn hình nón cụt (trên nhỏ, dưới rộng) phát ánh sáng ấm bên dưới.
    f.ellipse(canvas, 0, 0, 0.78, 0.78, 1.12, palette.ledWarning);
    f.cylinder(
      canvas,
      0,
      0,
      0.86,
      0.86,
      1.12,
      1.48,
      shade,
      topScale: f.variant == 2 ? 0.92 : 0.62,
    );
  }

  void _paintWhiteboard(Canvas canvas, _LocalFrame f) {
    // Khung nhôm treo tường cao độ z = 0.52..1.44.
    f.box(canvas, -0.96, -0.78, 0.96, 0.78, 0.54, 1.44, palette.metalLight);
    // Khay đựng bút lông phía dưới.
    f.box(canvas, -0.82, -0.60, 0.82, 0.92, 0.50, 0.55, palette.metalDark);

    if (f.isFrontVisible) {
      // Mặt bảng trắng bóng.
      f.frontQuad(
        canvas,
        -0.90,
        0.90,
        0.78,
        0.60,
        1.38,
        palette.paper,
        stroke: palette.outline,
      );
      // Bút lông màu nằm trên khay.
      f.frontQuad(canvas, -0.56, -0.34, 0.92, 0.52, 0.56, palette.ledInfo);
      f.frontQuad(canvas, -0.26, -0.04, 0.92, 0.52, 0.56, palette.ledError);
      f.frontQuad(canvas, 0.18, 0.42, 0.92, 0.52, 0.56, palette.metalDark.top);

      // Nội dung vẽ trên bảng theo biến thể.
      if (f.variant == 0) {
        // Sơ đồ khối (flowchart).
        f.frontQuad(
          canvas,
          -0.76,
          -0.34,
          0.78,
          1.04,
          1.26,
          palette.bookSpineAt(0),
          stroke: palette.outline,
        );
        f.frontQuad(
          canvas,
          -0.14,
          0.28,
          0.78,
          1.04,
          1.26,
          palette.bookSpineAt(2),
          stroke: palette.outline,
        );
        f.frontQuad(
          canvas,
          0.42,
          0.78,
          0.78,
          0.74,
          0.98,
          palette.bookSpineAt(1),
          stroke: palette.outline,
        );
        f.frontLine(
          canvas,
          -0.34,
          -0.14,
          0.78,
          1.15,
          palette.outlineStrong,
          width: 1.1,
        );
        f.line(
          canvas,
          0.28,
          0.78,
          1.12,
          0.42,
          0.78,
          0.90,
          palette.outlineStrong,
          width: 1.1,
        );
        f.frontLine(
          canvas,
          -0.74,
          0.22,
          0.78,
          0.84,
          palette.paperLine,
          width: 1.0,
        );
        f.frontLine(
          canvas,
          -0.74,
          0.08,
          0.78,
          0.72,
          palette.paperLine,
          width: 1.0,
        );
      } else if (f.variant == 1) {
        // Bảng Kanban giấy ghi chú 3 cột.
        f.line(
          canvas,
          -0.30,
          0.78,
          0.64,
          -0.30,
          0.78,
          1.34,
          palette.paperLine,
          width: 0.9,
        );
        f.line(
          canvas,
          0.30,
          0.78,
          0.64,
          0.30,
          0.78,
          1.34,
          palette.paperLine,
          width: 0.9,
        );
        f.frontQuad(
          canvas,
          -0.78,
          -0.44,
          0.78,
          1.08,
          1.26,
          palette.bookSpineAt(1),
        );
        f.frontQuad(
          canvas,
          -0.78,
          -0.44,
          0.78,
          0.82,
          1.00,
          palette.bookSpineAt(6),
        );
        f.frontQuad(
          canvas,
          -0.18,
          0.16,
          0.78,
          1.04,
          1.22,
          palette.bookSpineAt(0),
        );
        f.frontQuad(
          canvas,
          0.42,
          0.76,
          0.78,
          1.08,
          1.26,
          palette.bookSpineAt(2),
        );
        f.frontQuad(
          canvas,
          0.42,
          0.76,
          0.78,
          0.80,
          0.98,
          palette.bookSpineAt(2),
        );
      } else {
        // Biểu đồ cột + danh sách gạch đầu dòng.
        f.frontQuad(
          canvas,
          -0.74,
          -0.58,
          0.78,
          0.70,
          0.98,
          palette.bookSpineAt(0),
        );
        f.frontQuad(
          canvas,
          -0.52,
          -0.36,
          0.78,
          0.70,
          1.16,
          palette.bookSpineAt(2),
        );
        f.frontQuad(
          canvas,
          -0.30,
          -0.14,
          0.78,
          0.70,
          1.28,
          palette.bookSpineAt(1),
        );
        f.frontLine(
          canvas,
          0.04,
          0.76,
          0.78,
          1.22,
          palette.paperLine,
          width: 1.1,
        );
        f.frontLine(
          canvas,
          0.04,
          0.68,
          0.78,
          1.06,
          palette.paperLine,
          width: 1.1,
        );
        f.frontLine(
          canvas,
          0.04,
          0.74,
          0.78,
          0.90,
          palette.paperLine,
          width: 1.1,
        );
      }
    }
  }

  void _paintWallClock(Canvas canvas, _LocalFrame f) {
    final rimMat = f.variant == 1 ? palette.woodDark : palette.metalDark;
    const centerZ = 1.16;
    const radiusZ = 0.16;

    // Vỏ hộp mỏng gắn tường.
    f.box(
      canvas,
      -0.86,
      -0.76,
      0.86,
      0.76,
      centerZ - radiusZ,
      centerZ + radiusZ,
      rimMat,
    );

    // Mặt đồng hồ elip đứng chiếu đúng trục tường.
    final alongX = f.q.isEven;
    final faceV = f.isFrontVisible ? 0.82 : -0.82;
    final centerGrid = f.grid(0, faceV);
    final radiusH = f.halfW * 0.84;

    _iso.drawVerticalEllipse(
      canvas,
      cx: centerGrid.dx,
      cy: centerGrid.dy,
      cz: centerZ,
      radiusH: radiusH,
      radiusZ: radiusZ * 0.92,
      alongX: alongX,
      fill: rimMat.top,
      stroke: palette.outline,
      strokeWidth: palette.outlineWidth,
    );
    _iso.drawVerticalEllipse(
      canvas,
      cx: centerGrid.dx,
      cy: centerGrid.dy,
      cz: centerZ,
      radiusH: radiusH * 0.78,
      radiusZ: radiusZ * 0.74,
      alongX: alongX,
      fill: palette.paper,
      stroke: palette.outline,
      strokeWidth: 0.7,
    );

    // Kim giờ và kim phút theo biến thể (10:10, 02:45, 09:20).
    final (hourAngle, minAngle) = switch (f.variant) {
      1 => (math.pi / 6, math.pi),
      2 => (math.pi, -math.pi / 6),
      _ => (5 * math.pi / 6, math.pi / 6),
    };
    final hx = math.cos(hourAngle) * radiusH * 0.45;
    final hz = math.sin(hourAngle) * radiusZ * 0.45;
    final mx = math.cos(minAngle) * radiusH * 0.66;
    final mz = math.sin(minAngle) * radiusZ * 0.66;

    _iso.drawLine3D(
      canvas,
      centerGrid.dx,
      centerGrid.dy,
      centerZ,
      centerGrid.dx + (alongX ? hx : 0),
      centerGrid.dy + (alongX ? 0 : hx),
      centerZ + hz,
      color: palette.outlineStrong,
      strokeWidth: 1.3,
    );
    _iso.drawLine3D(
      canvas,
      centerGrid.dx,
      centerGrid.dy,
      centerZ,
      centerGrid.dx + (alongX ? mx : 0),
      centerGrid.dy + (alongX ? 0 : mx),
      centerZ + mz,
      color: palette.ledError,
      strokeWidth: 1.0,
    );
  }

  void _paintRug(Canvas canvas, _LocalFrame f) {
    final mat = palette.rugFor(f.variant);
    final accent = palette.bookSpineAt(f.variant * 2);

    // Thảm mỏng sát sàn.
    f.box(canvas, -0.96, -0.95, 0.96, 0.95, 0.0, 0.018, mat);
    // Viền trong thảm.
    f.topQuad(
      canvas,
      -0.84,
      -0.80,
      0.84,
      0.80,
      0.02,
      mat.left,
      stroke: palette.outline,
    );

    if (f.variant == 0) {
      // Họa tiết hình thoi hiện đại ở giữa.
      _iso.drawPolygon3D(
        canvas,
        [
          f.pt(0.0, -0.58, 0.022),
          f.pt(0.56, 0.0, 0.022),
          f.pt(0.0, 0.58, 0.022),
          f.pt(-0.56, 0.0, 0.022),
        ],
        fill: mat.top,
        stroke: accent,
        strokeWidth: 1.0,
      );
    } else if (f.variant == 1) {
      // Sọc dệt song song.
      for (final u in const [-0.62, -0.22, 0.22, 0.62]) {
        f.topQuad(canvas, u - 0.06, -0.76, u + 0.06, 0.76, 0.022, mat.top);
      }
    } else {
      // Ô kẻ ca-rô dịu + tua rua hai đầu.
      for (final u in const [-0.42, 0.0, 0.42]) {
        f.topLine(canvas, u, -0.78, u, 0.78, 0.022, palette.outline);
      }
      for (final v in const [-0.38, 0.0, 0.38]) {
        f.topLine(canvas, -0.82, v, 0.82, v, 0.022, palette.outline);
      }
    }
  }

  void _paintEntranceMat(Canvas canvas, _LocalFrame f) {
    final mat = palette.entranceMat;
    f.box(canvas, -0.96, -0.94, 0.96, 0.94, 0.0, 0.02, palette.metalDark);
    f.topQuad(
      canvas,
      -0.86,
      -0.82,
      0.86,
      0.82,
      0.022,
      mat.top,
      stroke: palette.outline,
    );
    // Rãnh chống trượt song song.
    for (var i = -3; i <= 3; i++) {
      final v = i * 0.20;
      f.topLine(canvas, -0.76, v, 0.76, v, 0.024, mat.right, width: 1.0);
    }
    if (f.variant != 0) {
      // Dải viền màu nhấn lối vào.
      f.topQuad(
        canvas,
        -0.44,
        -0.24,
        0.44,
        0.24,
        0.025,
        palette.fabricFor(f.variant).top,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 7. CẦU THANG, NHÀ VỆ SINH, BỒN RỬA, BÀN LAB, HỘP KHO, PHONE BOOTH
  // ---------------------------------------------------------------------------

  void _paintStairs(Canvas canvas, _LocalFrame f) {
    final stepMat = switch (f.variant) {
      1 => palette.plasticGray,
      2 => palette.woodDark,
      _ => palette.woodLight,
    };
    const steps = 8;
    const maxRise = 1.24;

    f.shadowRect(canvas, -0.96, -0.96, 0.96, 0.96);

    // Các bậc thang đi lên từ +v (thấp) về -v (cao), sắp xếp theo chiều sâu
    // để quay 4 hướng đều che khuất chính xác.
    final parts = <_Part>[];
    for (var i = 0; i < steps; i++) {
      // i = 0 là bậc cao nhất ở -v; i = steps - 1 là bậc thấp nhất ở +v.
      final v0 = -0.94 + (i / steps) * 1.88;
      final v1 = -0.94 + ((i + 1) / steps) * 1.88;
      final topZ = ((steps - i) / steps) * maxRise;
      parts.add(
        _Part(f.rect(-0.84, v0, 0.84, v1), () {
          f.box(canvas, -0.84, v0, 0.84, v1, 0.0, topZ, stepMat);
          // Viền chống trượt mép bậc.
          f.topLine(
            canvas,
            -0.80,
            v1 - 0.03,
            0.80,
            v1 - 0.03,
            topZ + 0.005,
            palette.metalDark.top,
            width: 1.1,
          );
        }),
      );
    }
    // Hai dải lan can bên trái (-u) và phải (+u).
    for (final sideU in const [-0.90, 0.90]) {
      parts.add(
        _Part(f.rect(sideU - 0.06, -0.94, sideU + 0.06, 0.94), () {
          const railBoost = 0.28;
          // Trụ lan can tại bậc đầu, giữa và cuối.
          f.line(
            canvas,
            sideU,
            0.84,
            0.16,
            sideU,
            0.84,
            0.16 + railBoost,
            palette.metalDark.right,
            width: 1.5,
          );
          f.line(
            canvas,
            sideU,
            0.0,
            0.66,
            sideU,
            0.0,
            0.66 + railBoost,
            palette.metalDark.right,
            width: 1.5,
          );
          f.line(
            canvas,
            sideU,
            -0.84,
            maxRise,
            sideU,
            -0.84,
            maxRise + railBoost,
            palette.metalDark.right,
            width: 1.5,
          );
          // Thanh tay vịn nghiêng chạy dọc cầu thang (đỉnh <= 1.52).
          f.line(
            canvas,
            sideU,
            0.84,
            0.16 + railBoost,
            sideU,
            -0.84,
            maxRise + railBoost,
            palette.metalLight.top,
            width: 2.0,
          );
        }),
      );
    }

    f.drawSorted(canvas, parts);
  }

  void _paintToiletStall(Canvas canvas, _LocalFrame f) {
    final wallMat = f.variant == 1 ? palette.plasticGray : palette.plasticLight;
    final doorAccent = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.94, -0.94, 0.94, 0.94);

    f.drawSorted(canvas, [
      // Vách lưng sau (-v).
      _Part(f.rect(-0.94, -0.94, 0.94, -0.82), () {
        f.box(canvas, -0.94, -0.94, 0.94, -0.82, 0.0, 1.34, wallMat);
      }),
      // Vách ngăn bên trái (-u) có chân đế cao ráo.
      _Part(f.rect(-0.94, -0.82, -0.82, 0.82), () {
        f.box(canvas, -0.92, -0.76, -0.84, -0.66, 0.0, 0.12, palette.metalDark);
        f.box(canvas, -0.92, 0.66, -0.84, 0.76, 0.0, 0.12, palette.metalDark);
        f.box(canvas, -0.94, -0.82, -0.82, 0.82, 0.12, 1.34, wallMat);
      }),
      // Vách ngăn bên phải (+u).
      _Part(f.rect(0.82, -0.82, 0.94, 0.82), () {
        f.box(canvas, 0.84, -0.76, 0.92, -0.66, 0.0, 0.12, palette.metalDark);
        f.box(canvas, 0.84, 0.66, 0.92, 0.76, 0.0, 0.12, palette.metalDark);
        f.box(canvas, 0.82, -0.82, 0.94, 0.82, 0.12, 1.34, wallMat);
      }),
      // Bồn cầu sứ trắng bên trong buồng (thấy rõ từ góc nhìn isometric trên xuống).
      _Part(f.rect(-0.46, -0.78, 0.46, 0.24), () {
        // Két nước.
        f.box(
          canvas,
          -0.44,
          -0.78,
          0.44,
          -0.44,
          0.26,
          0.64,
          palette.plasticLight,
        );
        // Thân & bệ ngồi oval.
        f.cylinder(
          canvas,
          0,
          -0.14,
          0.36,
          0.32,
          0.0,
          0.30,
          palette.plasticLight,
        );
        f.ellipse(canvas, 0, -0.14, 0.22, 0.20, 0.305, palette.waterTint);
        // Cuộn giấy vệ sinh gắn vách.
        f.box(
          canvas,
          -0.78,
          -0.26,
          -0.58,
          -0.06,
          0.42,
          0.54,
          _flatMat(palette.paper),
        );
      }),
      // Cửa buồng vệ sinh mặt trước (+v) có khoá báo trống/có người.
      _Part(f.rect(-0.94, 0.82, 0.94, 0.94), () {
        f.box(canvas, -0.94, 0.82, -0.74, 0.94, 0.0, 1.34, wallMat);
        f.box(canvas, 0.74, 0.82, 0.94, 0.94, 0.0, 1.34, wallMat);
        f.box(canvas, -0.72, 0.83, 0.72, 0.93, 0.12, 1.28, doorAccent);
        // Tay nắm & đèn báo trạng thái.
        f.frontQuad(
          canvas,
          0.42,
          0.62,
          0.93,
          0.64,
          0.76,
          f.variant == 2 ? palette.ledError : palette.ledActive,
          stroke: palette.outline,
        );
      }),
    ]);
  }

  void _paintSink(Canvas canvas, _LocalFrame f) {
    final cabinet = f.variant == 1 ? palette.woodLight : palette.plasticGray;
    f.shadowRect(canvas, -0.94, -0.90, 0.94, 0.90);

    // Tủ chậu rửa dưới.
    f.box(canvas, -0.92, -0.84, 0.92, 0.84, 0.0, 0.56, cabinet);
    if (f.isFrontVisible) {
      f.frontQuad(
        canvas,
        -0.84,
        -0.04,
        0.84,
        0.08,
        0.50,
        cabinet.top,
        stroke: palette.outline,
      );
      f.frontQuad(
        canvas,
        0.04,
        0.84,
        0.84,
        0.08,
        0.50,
        cabinet.top,
        stroke: palette.outline,
      );
      f.frontLine(
        canvas,
        -0.18,
        -0.10,
        0.84,
        0.34,
        palette.metalDark.right,
        width: 1.3,
      );
      f.frontLine(
        canvas,
        0.10,
        0.18,
        0.84,
        0.34,
        palette.metalDark.right,
        width: 1.3,
      );
    }

    // Mặt đá lavabo + chậu rửa âm + vòi inox + bình xà phòng.
    f.box(canvas, -0.94, -0.90, 0.94, 0.90, 0.56, 0.62, palette.plasticLight);
    f.ellipse(
      canvas,
      -0.06,
      0.04,
      0.44,
      0.56,
      0.625,
      palette.plasticGray.top,
      stroke: palette.outline,
    );
    f.ellipse(canvas, -0.06, 0.04, 0.32, 0.40, 0.628, palette.waterTint);
    f.line(
      canvas,
      -0.06,
      -0.66,
      0.62,
      -0.06,
      -0.66,
      0.78,
      palette.metalLight.top,
      width: 1.6,
    );
    f.line(
      canvas,
      -0.06,
      -0.66,
      0.78,
      -0.06,
      -0.22,
      0.76,
      palette.metalLight.top,
      width: 1.6,
    );
    f.cylinder(
      canvas,
      0.64,
      -0.44,
      0.10,
      0.18,
      0.62,
      0.76,
      palette.fabricFor(f.variant),
    );

    // Gương soi gắn tường phía trên chậu rửa.
    f.box(canvas, -0.82, -0.90, 0.82, -0.76, 0.78, 1.38, palette.metalLight);
    if (f.isFrontVisible) {
      f.frontQuad(
        canvas,
        -0.74,
        0.74,
        -0.76,
        0.84,
        1.32,
        palette.glassFill,
        stroke: palette.outline,
      );
      f.line(
        canvas,
        -0.58,
        -0.76,
        1.24,
        -0.06,
        -0.76,
        0.90,
        palette.glassHighlight,
        width: 1.5,
      );
    }
  }

  void _paintLabBench(Canvas canvas, _LocalFrame f) {
    final benchTop = f.variant == 2 ? palette.metalLight : palette.plasticGray;
    final stoolColor = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.94, -0.92, 0.94, 0.24);
    f.shadowEllipse(canvas, 0, 0.66, 0.22, 0.26);

    f.drawSorted(canvas, [
      _Part(f.rect(-0.94, -0.90, 0.94, 0.22), () {
        // Khung chân thép công nghiệp & kệ thiết bị dưới.
        f.box(canvas, -0.92, -0.86, -0.82, -0.70, 0.0, 0.40, palette.metalDark);
        f.box(canvas, 0.82, -0.86, 0.92, -0.70, 0.0, 0.40, palette.metalDark);
        f.box(canvas, -0.92, 0.06, -0.82, 0.20, 0.0, 0.40, palette.metalDark);
        f.box(canvas, 0.82, 0.06, 0.92, 0.20, 0.0, 0.40, palette.metalDark);
        f.box(canvas, -0.84, -0.80, 0.84, 0.12, 0.12, 0.16, palette.metalDark);
        // Bộ nguồn kiểm thử đặt kệ dưới.
        f.box(
          canvas,
          -0.68,
          -0.58,
          -0.18,
          0.02,
          0.16,
          0.32,
          palette.plasticLight,
        );

        // Mặt bàn lab dày chống tĩnh điện.
        f.box(canvas, -0.94, -0.90, 0.94, 0.22, 0.40, 0.46, benchTop);
        // Thảm chống tĩnh điện & bo mạch thử nghiệm.
        f.topQuad(
          canvas,
          -0.46,
          -0.34,
          0.36,
          0.12,
          0.465,
          palette.fabricFor(0).right,
          stroke: palette.outline,
        );
        f.box(
          canvas,
          -0.22,
          -0.20,
          0.12,
          0.04,
          0.465,
          0.49,
          palette.foliage[0],
        );

        // Kệ nâng thiết bị đo phía sau bàn (-v).
        f.box(
          canvas,
          -0.90,
          -0.88,
          -0.82,
          -0.42,
          0.46,
          0.72,
          palette.metalDark,
        );
        f.box(canvas, 0.82, -0.88, 0.90, -0.42, 0.46, 0.72, palette.metalDark);
        f.box(
          canvas,
          -0.90,
          -0.88,
          0.90,
          -0.40,
          0.70,
          0.75,
          palette.metalLight,
        );

        // Máy hiện sóng (oscilloscope) với màn hình hiển thị sóng xanh.
        f.box(
          canvas,
          -0.76,
          -0.84,
          -0.16,
          -0.44,
          0.75,
          1.08,
          palette.plasticLight,
        );
        f.frontQuad(
          canvas,
          -0.70,
          -0.34,
          -0.44,
          0.82,
          1.02,
          palette.screenBezel,
          stroke: palette.outline,
        );
        if (f.isFrontVisible) {
          _iso.drawPolyline3D(
            canvas,
            [
              f.pt(-0.68, -0.44, 0.92),
              f.pt(-0.58, -0.44, 0.98),
              f.pt(-0.50, -0.44, 0.86),
              f.pt(-0.42, -0.44, 0.98),
              f.pt(-0.36, -0.44, 0.92),
            ],
            color: palette.screenAccent,
            strokeWidth: 1.2,
          );
        }
        // Bộ đo nguồn / khay linh kiện màu bên phải kệ trên.
        f.box(
          canvas,
          0.02,
          -0.82,
          0.44,
          -0.46,
          0.75,
          0.98,
          palette.plasticGray,
        );
        f.frontQuad(canvas, 0.08, 0.36, -0.46, 0.86, 0.94, palette.ledWarning);
        f.cylinder(
          canvas,
          0.66,
          -0.64,
          0.08,
          0.14,
          0.75,
          0.96,
          _shadeSimple(palette.bookSpineAt(f.variant + 2)),
        );
      }),
      // Ghế đẩu lab tròn tại seatOffset (+v).
      _Part(f.rect(-0.22, 0.42, 0.22, 0.92), () {
        f.cylinder(canvas, 0, 0.66, 0.18, 0.22, 0.0, 0.04, palette.metalDark);
        f.cylinder(canvas, 0, 0.66, 0.05, 0.06, 0.04, 0.28, palette.metalDark);
        f.cylinder(canvas, 0, 0.66, 0.18, 0.22, 0.28, 0.34, stoolColor);
      }),
    ]);
  }

  void _paintStorageBox(Canvas canvas, _LocalFrame f) {
    f.shadowRect(canvas, -0.92, -0.92, 0.92, 0.92);

    if (f.variant == 2) {
      // Thùng nhựa công nghiệp có nắp màu & chốt khoá.
      final lid = palette.fabricFor(0);
      f.box(canvas, -0.86, -0.86, 0.86, 0.86, 0.0, 0.48, palette.plasticGray);
      f.box(canvas, -0.92, -0.92, 0.92, 0.92, 0.48, 0.56, lid);
      f.frontQuad(
        canvas,
        -0.54,
        -0.34,
        0.92,
        0.44,
        0.54,
        palette.metalDark.top,
      );
      f.frontQuad(canvas, 0.34, 0.54, 0.92, 0.44, 0.54, palette.metalDark.top);
    } else if (f.variant == 1) {
      // Hai thùng carton xếp chồng.
      f.box(canvas, -0.90, -0.90, 0.90, 0.90, 0.0, 0.44, palette.woodLight);
      f.frontQuad(
        canvas,
        -0.54,
        0.16,
        0.90,
        0.22,
        0.36,
        palette.paper,
        stroke: palette.outline,
      );
      f.box(canvas, -0.72, -0.72, 0.72, 0.72, 0.44, 0.82, palette.woodWarm);
      // Băng keo niêm phong nắp thùng trên.
      f.topQuad(canvas, -0.14, -0.72, 0.14, 0.72, 0.825, palette.woodLight.top);
    } else {
      // Thùng lưu trữ hồ sơ có nắp rời và lỗ tay cầm.
      f.box(canvas, -0.88, -0.88, 0.88, 0.88, 0.0, 0.46, palette.woodLight);
      f.box(canvas, -0.92, -0.92, 0.92, 0.92, 0.46, 0.55, palette.woodWarm);
      f.frontQuad(
        canvas,
        -0.34,
        0.34,
        0.88,
        0.30,
        0.38,
        palette.woodDark.right,
      );
      f.frontQuad(
        canvas,
        -0.46,
        0.46,
        0.88,
        0.10,
        0.24,
        palette.paper,
        stroke: palette.outline,
      );
    }
  }

  void _paintPhoneBooth(Canvas canvas, _LocalFrame f) {
    final shell = f.variant == 1 ? palette.plasticLight : palette.metalDark;
    final felt = palette.fabricFor(f.variant);

    f.shadowRect(canvas, -0.95, -0.95, 0.95, 0.95);

    // Sàn & vách sau/hai bên cách âm.
    f.box(canvas, -0.95, -0.95, 0.95, 0.95, 0.0, 0.06, shell);

    f.drawSorted(canvas, [
      // Vách lưng (-v).
      _Part(f.rect(-0.95, -0.95, 0.95, -0.82), () {
        f.box(canvas, -0.95, -0.95, 0.95, -0.82, 0.06, 1.46, shell);
        f.frontQuad(canvas, -0.82, 0.82, -0.82, 0.10, 1.42, felt.left);
      }),
      // Vách bên trái (-u).
      _Part(f.rect(-0.95, -0.82, -0.82, 0.82), () {
        f.box(canvas, -0.95, -0.82, -0.82, 0.82, 0.06, 1.46, shell);
      }),
      // Nội thất bên trong buồng: bàn nhỏ gắn vách + ghế đẩu cao.
      _Part(f.rect(-0.76, -0.78, 0.76, 0.74), () {
        f.box(canvas, -0.76, -0.78, 0.76, -0.26, 0.48, 0.54, palette.woodLight);
        f.cylinder(
          canvas,
          0.0,
          0.28,
          0.24,
          0.24,
          0.06,
          0.34,
          palette.metalDark,
          topScale: 0.35,
        );
        f.cylinder(canvas, 0.0, 0.28, 0.28, 0.28, 0.34, 0.40, felt);
      }),
      // Vách bên phải (+u).
      _Part(f.rect(0.82, -0.82, 0.95, 0.82), () {
        f.box(canvas, 0.82, -0.82, 0.95, 0.82, 0.06, 1.46, shell);
      }),
      // Cửa kính toàn phần mặt trước (+v) với tay nắm dọc.
      _Part(f.rect(-0.95, 0.82, 0.95, 0.95), () {
        f.box(canvas, -0.95, 0.82, -0.82, 0.95, 0.06, 1.46, shell);
        f.box(canvas, 0.82, 0.82, 0.95, 0.95, 0.06, 1.46, shell);
        final glassMat = IsoMaterial(
          top: palette.glassHighlight,
          left: palette.glassFill,
          right: palette.glassFill,
        );
        f.box(canvas, -0.82, 0.85, 0.82, 0.92, 0.08, 1.44, glassMat);
        if (f.isFrontVisible) {
          f.line(
            canvas,
            -0.62,
            0.92,
            1.32,
            0.12,
            0.92,
            0.54,
            palette.glassHighlight,
            width: 1.5,
          );
          f.frontQuad(
            canvas,
            0.58,
            0.68,
            0.92,
            0.56,
            0.96,
            palette.metalLight.top,
            stroke: palette.outline,
          );
        }
      }),
    ]);

    // Nóc buồng có bộ thông gió.
    f.box(canvas, -0.95, -0.95, 0.95, 0.95, 1.46, 1.54, shell);
    f.topQuad(
      canvas,
      -0.36,
      -0.36,
      0.36,
      0.36,
      1.545,
      palette.plasticGray.top,
      stroke: palette.outline,
    );
  }

  // ---------------------------------------------------------------------------
  // HÀM HỖ TRỢ DÙNG CHUNG (MÀN HÌNH, GHẾ TÍCH HỢP, VẬT LIỆU PHỤ)
  // ---------------------------------------------------------------------------

  void _drawMonitor(
    Canvas canvas,
    _LocalFrame f, {
    required double uCenter,
    required double vBack,
    required double halfSpan,
    required double baseZ,
    required double height,
  }) {
    // Chân đế & cổ màn hình.
    f.box(
      canvas,
      uCenter - halfSpan * 0.42,
      vBack - 0.12,
      uCenter + halfSpan * 0.42,
      vBack + 0.14,
      baseZ,
      baseZ + 0.025,
      palette.metalDark,
    );
    f.box(
      canvas,
      uCenter - halfSpan * 0.14,
      vBack - 0.08,
      uCenter + halfSpan * 0.14,
      vBack + 0.04,
      baseZ + 0.025,
      baseZ + height * 0.34,
      palette.metalDark,
    );
    // Thân màn hình.
    final zBottom = baseZ + height * 0.24;
    final zTop = baseZ + height;
    f.box(
      canvas,
      uCenter - halfSpan,
      vBack - 0.06,
      uCenter + halfSpan,
      vBack + 0.06,
      zBottom,
      zTop,
      _flatMat(palette.screenBezel),
    );
    // Mặt hiển thị sáng quay về người ngồi (+v).
    if (f.isFrontVisible) {
      f.frontQuad(
        canvas,
        uCenter - halfSpan * 0.88,
        uCenter + halfSpan * 0.88,
        vBack + 0.06,
        zBottom + 0.025,
        zTop - 0.025,
        palette.screenGlow,
      );
      // 2 dòng code sáng trên màn hình.
      f.frontLine(
        canvas,
        uCenter - halfSpan * 0.72,
        uCenter + halfSpan * 0.36,
        vBack + 0.06,
        zTop - (zTop - zBottom) * 0.34,
        palette.screenCodeLine,
        width: 1.1,
      );
      f.frontLine(
        canvas,
        uCenter - halfSpan * 0.72,
        uCenter + halfSpan * 0.62,
        vBack + 0.06,
        zTop - (zTop - zBottom) * 0.58,
        palette.screenAccent,
        width: 1.1,
      );
    }
  }

  void _drawIntegratedChair(
    Canvas canvas,
    _LocalFrame f, {
    required double uCenter,
    required double vCenter,
    required double halfU,
    required double halfV,
    required bool backOnPositiveV,
    required IsoMaterial fabric,
    required bool highBack,
  }) {
    // Chân trụ & đế xoay.
    f.line(
      canvas,
      uCenter - halfU * 0.7,
      vCenter - halfV * 0.7,
      0.02,
      uCenter + halfU * 0.7,
      vCenter + halfV * 0.7,
      0.02,
      palette.metalDark.right,
      width: 1.3,
    );
    f.line(
      canvas,
      uCenter - halfU * 0.7,
      vCenter + halfV * 0.7,
      0.02,
      uCenter + halfU * 0.7,
      vCenter - halfV * 0.7,
      0.02,
      palette.metalDark.right,
      width: 1.3,
    );
    f.cylinder(
      canvas,
      uCenter,
      vCenter,
      halfU * 0.24,
      halfV * 0.24,
      0.02,
      0.22,
      palette.metalDark,
    );

    final backThickness = halfV * 0.36;
    final backV0 = backOnPositiveV
        ? vCenter + halfV - backThickness
        : vCenter - halfV;
    final backV1 = backOnPositiveV
        ? vCenter + halfV
        : vCenter - halfV + backThickness;
    final seatV0 = backOnPositiveV ? vCenter - halfV : backV1;
    final seatV1 = backOnPositiveV ? backV0 : vCenter + halfV;
    final backTopZ = highBack ? 0.78 : 0.62;

    f.drawSorted(canvas, [
      _Part(f.rect(uCenter - halfU, seatV0, uCenter + halfU, seatV1), () {
        f.box(
          canvas,
          uCenter - halfU,
          seatV0,
          uCenter + halfU,
          seatV1,
          0.22,
          0.30,
          fabric,
        );
      }),
      _Part(f.rect(uCenter - halfU, backV0, uCenter + halfU, backV1), () {
        f.box(
          canvas,
          uCenter - halfU,
          backV0,
          uCenter + halfU,
          backV1,
          0.26,
          backTopZ,
          fabric,
        );
      }),
    ]);
  }

  void _paintWallTv(Canvas canvas, _LocalFrame f) {
    final frameMat = _flatMat(palette.screenBezel);

    f.drawSorted(canvas, [
      // Giá treo tường phía sau (-v).
      _Part(f.rect(-0.46, -0.88, 0.46, -0.36), () {
        f.box(canvas, -0.44, -0.88, 0.44, -0.36, 0.92, 1.28, palette.metalDark);
        f.box(
          canvas,
          -0.18,
          -0.88,
          0.18,
          -0.36,
          1.04,
          1.16,
          palette.metalLight,
        );
      }),
      // Thân TV màn hình phẳng siêu mỏng treo ở cao độ z = 0.70..1.48.
      _Part(f.rect(-0.94, -0.36, 0.94, 0.78), () {
        // Viền dưới / thanh loa mảnh tích hợp.
        f.box(canvas, -0.94, -0.32, 0.94, 0.78, 0.70, 0.74, palette.metalDark);
        // Khung TV chính.
        f.box(canvas, -0.94, -0.36, 0.94, 0.72, 0.74, 1.48, frameMat);

        if (f.isFrontVisible) {
          // Đèn nguồn nhỏ trên viền dưới góc phải.
          f.frontQuad(canvas, 0.74, 0.84, 0.78, 0.71, 0.735, palette.ledActive);

          // Màn hình đang bật.
          f.frontQuad(
            canvas,
            -0.88,
            0.88,
            0.72,
            0.78,
            1.43,
            palette.tvScreenBase,
            stroke: palette.outline,
          );

          if (f.variant == 0) {
            // Biến thể 0: Phim điện ảnh màn ảnh rộng có dải màu và sọc sáng.
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              1.35,
              1.42,
              palette.screenBezel,
            );
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              0.79,
              0.85,
              palette.screenBezel,
            );
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              1.13,
              1.35,
              palette.screenGlow,
            );
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              0.98,
              1.13,
              palette.tvScreenWarm,
            );
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              0.85,
              0.98,
              palette.tvScreenCool,
            );
            // Sọc sáng chéo phản chiếu kiểu phim.
            f.line(
              canvas,
              -0.68,
              0.72,
              1.33,
              -0.22,
              0.72,
              0.89,
              palette.screenCodeLine,
              width: 1.5,
            );
            f.line(
              canvas,
              -0.44,
              0.72,
              1.33,
              0.04,
              0.72,
              0.89,
              palette.glassHighlight,
              width: 1.2,
            );
            f.line(
              canvas,
              0.16,
              0.72,
              1.32,
              0.56,
              0.72,
              0.92,
              palette.screenCodeLine,
              width: 1.1,
            );
            // Dòng phụ đề mảnh phía dưới.
            f.frontLine(
              canvas,
              -0.44,
              0.44,
              0.72,
              0.89,
              palette.paper,
              width: 1.1,
            );
          } else if (f.variant == 1) {
            // Biến thể 1: Trận đấu thể thao trực tiếp với sân cỏ và bảng tỷ số.
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              1.14,
              1.41,
              palette.tvScreenCool,
            );
            f.frontQuad(
              canvas,
              -0.86,
              0.86,
              0.72,
              0.80,
              1.14,
              palette.screenAccent,
            );
            // Đường kẻ sân và sọc sáng màn hình.
            f.frontLine(
              canvas,
              -0.82,
              0.82,
              0.72,
              1.00,
              palette.paper,
              width: 1.0,
            );
            f.line(
              canvas,
              0.0,
              0.72,
              0.82,
              0.0,
              0.72,
              1.12,
              palette.paper,
              width: 1.0,
            );
            // Bảng tỷ số góc trên-trái.
            f.frontQuad(
              canvas,
              -0.82,
              -0.30,
              0.72,
              1.27,
              1.38,
              palette.screenBezel,
            );
            f.frontQuad(
              canvas,
              -0.78,
              -0.66,
              0.72,
              1.30,
              1.35,
              palette.ledError,
            );
            f.frontQuad(
              canvas,
              -0.60,
              -0.36,
              0.72,
              1.30,
              1.35,
              palette.ledWarning,
            );
            // Ánh sáng chéo trên mặt kính.
            f.line(
              canvas,
              0.12,
              0.72,
              1.39,
              0.70,
              0.72,
              0.84,
              palette.screenCodeLine,
              width: 1.4,
            );
          } else {
            // Biến thể 2: Phim viễn tưởng / hoạt hình với dải sáng chéo và thanh phát.
            _iso.drawPolygon3D(canvas, [
              f.pt(-0.84, 0.72, 1.38),
              f.pt(-0.32, 0.72, 1.38),
              f.pt(-0.62, 0.72, 0.88),
              f.pt(-0.84, 0.72, 0.88),
            ], fill: palette.screenGlow);
            _iso.drawPolygon3D(canvas, [
              f.pt(-0.22, 0.72, 1.38),
              f.pt(0.28, 0.72, 1.38),
              f.pt(-0.08, 0.72, 0.88),
              f.pt(-0.52, 0.72, 0.88),
            ], fill: palette.tvScreenWarm);
            _iso.drawPolygon3D(canvas, [
              f.pt(0.38, 0.72, 1.38),
              f.pt(0.84, 0.72, 1.38),
              f.pt(0.54, 0.72, 0.88),
              f.pt(0.06, 0.72, 0.88),
            ], fill: palette.tvScreenCool);
            f.line(
              canvas,
              -0.76,
              0.72,
              1.34,
              0.68,
              0.72,
              1.02,
              palette.screenCodeLine,
              width: 1.3,
            );
            // Thanh tiến trình phim phía dưới.
            f.frontLine(
              canvas,
              -0.78,
              0.78,
              0.72,
              0.83,
              palette.paperLine,
              width: 1.2,
            );
            f.frontLine(
              canvas,
              -0.78,
              0.16,
              0.72,
              0.83,
              palette.ledError,
              width: 1.4,
            );
          }
        }

        if (f.isBackVisible) {
          // Khe tản nhiệt và tem thông số mặt sau TV.
          for (final z in const [1.36, 1.29, 1.22]) {
            f.backLine(
              canvas,
              -0.68,
              0.68,
              -0.36,
              z,
              palette.outlineStrong,
              width: 0.9,
            );
          }
          f.backQuad(
            canvas,
            -0.28,
            0.28,
            -0.36,
            0.82,
            0.96,
            palette.metalDark.left,
            stroke: palette.outline,
          );
        }
      }),
    ]);
  }

  void _paintCoffeeMachine(Canvas canvas, _LocalFrame f) {
    final bodyMat = switch (f.variant) {
      1 => palette.coffeeBody,
      2 => palette.plasticLight,
      _ => palette.metalDark,
    };
    final pedestalMat = switch (f.variant) {
      1 => palette.woodDark,
      2 => palette.plasticGray,
      _ => palette.metalDark,
    };
    final cupMat = switch (f.variant) {
      1 => palette.terracotta,
      2 => palette.fabricFor(0),
      _ => palette.plasticLight,
    };

    f.shadowRect(canvas, -0.88, -0.88, 0.88, 0.88);

    // Chân tủ đứng (z = 0.0..0.58).
    f.box(canvas, -0.84, -0.80, 0.84, 0.80, 0.0, 0.06, palette.metalDark);
    f.box(canvas, -0.80, -0.76, 0.80, 0.74, 0.06, 0.52, pedestalMat);
    if (f.isFrontVisible) {
      f.frontQuad(
        canvas,
        -0.66,
        0.66,
        0.74,
        0.12,
        0.46,
        pedestalMat.top,
        stroke: palette.outline,
      );
      f.frontLine(
        canvas,
        0.38,
        0.56,
        0.74,
        0.34,
        palette.metalLight.top,
        width: 1.3,
      );
    }
    // Mặt kệ inox đỡ máy pha.
    f.box(canvas, -0.84, -0.80, 0.84, 0.80, 0.52, 0.58, palette.metalLight);

    // Thân máy pha cà phê phía trên, sắp xếp chiều sâu để xoay 4 hướng chuẩn.
    f.drawSorted(canvas, [
      // Cột thân sau chứa bình nước / nồi hơi.
      _Part(f.rect(-0.78, -0.76, 0.78, 0.10), () {
        f.box(canvas, -0.78, -0.76, 0.78, 0.10, 0.58, 1.10, bodyMat);
        if (f.isFrontVisible) {
          // Tấm ốp inox trong hốc pha.
          f.frontQuad(
            canvas,
            -0.64,
            0.64,
            0.10,
            0.62,
            0.90,
            palette.metalLight.left,
            stroke: palette.outline,
          );
        }
        if (f.isBackVisible) {
          for (final z in const [0.74, 0.84, 0.94]) {
            f.backLine(
              canvas,
              -0.56,
              0.56,
              -0.76,
              z,
              palette.outlineStrong,
              width: 0.9,
            );
          }
        }
      }),
      // Khoang pha phía trước: khay hứng, cốc, vòi pha và đầu điều khiển nhô ra.
      _Part(f.rect(-0.78, 0.10, 0.78, 0.76), () {
        // Khay hứng nước (drip tray) có lưới kim loại.
        f.box(canvas, -0.62, 0.12, 0.62, 0.76, 0.58, 0.62, palette.metalDark);
        for (final v in const [0.24, 0.38, 0.52, 0.66]) {
          f.topLine(
            canvas,
            -0.52,
            v,
            0.52,
            v,
            0.624,
            palette.metalLight.top,
            width: 0.85,
          );
        }

        // Cốc cà phê đặt trên khay hứng (biến thể 1 pha 2 cốc espresso đôi).
        if (f.variant == 1) {
          for (final cupU in const [-0.22, 0.22]) {
            f.cylinder(canvas, cupU, 0.44, 0.14, 0.14, 0.62, 0.75, cupMat);
            f.ellipse(
              canvas,
              cupU,
              0.44,
              0.10,
              0.10,
              0.755,
              palette.coffeeLiquid,
            );
            f.line(
              canvas,
              cupU,
              0.44,
              0.84,
              cupU,
              0.44,
              0.755,
              palette.coffeeLiquid,
              width: 1.1,
            );
          }
        } else {
          f.cylinder(canvas, 0.0, 0.44, 0.19, 0.19, 0.62, 0.77, cupMat);
          f.ellipse(canvas, 0.0, 0.44, 0.14, 0.14, 0.775, palette.coffeeLiquid);
          // Quai cốc nhỏ bên phải.
          f.line(
            canvas,
            0.18,
            0.44,
            0.74,
            0.29,
            0.44,
            0.73,
            cupMat.right,
            width: 1.2,
          );
          f.line(
            canvas,
            0.29,
            0.44,
            0.73,
            0.29,
            0.44,
            0.66,
            cupMat.right,
            width: 1.2,
          );
          f.line(
            canvas,
            0.29,
            0.44,
            0.66,
            0.18,
            0.44,
            0.66,
            cupMat.right,
            width: 1.2,
          );
          // Dòng cà phê nhỏ chảy từ vòi vào cốc.
          f.line(
            canvas,
            0.0,
            0.44,
            0.84,
            0.0,
            0.44,
            0.775,
            palette.coffeeLiquid,
            width: 1.2,
          );
        }

        // Vòi pha (group head), tay cầm lọc và vòi đánh sữa.
        f.box(canvas, -0.24, 0.24, 0.24, 0.58, 0.84, 0.90, palette.metalDark);
        f.line(
          canvas,
          -0.08,
          0.42,
          0.84,
          -0.08,
          0.42,
          0.80,
          palette.metalLight.top,
          width: 1.4,
        );
        f.line(
          canvas,
          0.08,
          0.42,
          0.84,
          0.08,
          0.42,
          0.80,
          palette.metalLight.top,
          width: 1.4,
        );
        f.line(
          canvas,
          -0.22,
          0.46,
          0.87,
          -0.54,
          0.66,
          0.85,
          palette.metalDark.right,
          width: 1.8,
        );
        f.line(
          canvas,
          0.48,
          0.34,
          0.90,
          0.58,
          0.56,
          0.72,
          palette.metalLight.top,
          width: 1.3,
        );

        // Đầu máy điều khiển nhô phía trên khoang pha (z = 0.90..1.10).
        f.box(canvas, -0.78, 0.10, 0.78, 0.76, 0.90, 1.10, bodyMat);
        if (f.isFrontVisible) {
          // Bảng điều khiển phía trước.
          f.frontQuad(
            canvas,
            -0.68,
            0.68,
            0.76,
            0.94,
            1.07,
            palette.screenBezel,
            stroke: palette.outline,
          );
          // Màn hình nhỏ hiển thị nhiệt độ / chế độ pha.
          f.frontQuad(
            canvas,
            -0.58,
            -0.10,
            0.76,
            0.97,
            1.04,
            palette.screenGlow,
          );
          // Hai nút chọn espresso / americano.
          f.frontQuad(
            canvas,
            0.0,
            0.14,
            0.76,
            0.98,
            1.03,
            palette.plasticLight.top,
          );
          f.frontQuad(
            canvas,
            0.20,
            0.34,
            0.76,
            0.98,
            1.03,
            palette.plasticLight.top,
          );
          // Đèn đỏ nhỏ báo nguồn/nhiệt đang bật.
          f.frontQuad(canvas, 0.46, 0.58, 0.76, 0.98, 1.04, palette.ledError);
        }
      }),
    ]);

    // Khay giữ ấm cốc và phễu hạt cà phê trên nóc máy (đỉnh z = 1.18 <= 1.2).
    f.topQuad(
      canvas,
      -0.66,
      -0.66,
      0.66,
      0.64,
      1.104,
      palette.metalLight.top,
      stroke: palette.outline,
    );
    final hopperMat = IsoMaterial(
      top: palette.glassHighlight,
      left: palette.glassFill,
      right: palette.glassFill,
    );
    f.cylinder(
      canvas,
      0.0,
      -0.32,
      0.30,
      0.28,
      1.10,
      1.18,
      hopperMat,
      topScale: 1.08,
    );
    f.ellipse(canvas, 0.0, -0.32, 0.26, 0.24, 1.18, palette.coffeeLiquid);
  }

  IsoMaterial _flatMat(Color color) {
    final hsl = HSLColor.fromColor(color);
    return IsoMaterial(
      top: hsl
          .withLightness((hsl.lightness + 0.04).clamp(0.12, 0.96))
          .toColor(),
      left: color,
      right: hsl
          .withLightness((hsl.lightness - 0.08).clamp(0.08, 0.88))
          .toColor(),
    );
  }

  IsoMaterial _shadeSimple(Color color) {
    final hsl = HSLColor.fromColor(color).withAlpha(1.0);
    return IsoMaterial(
      top: hsl
          .withLightness((hsl.lightness + 0.08).clamp(0.16, 0.94))
          .toColor(),
      left: hsl
          .withLightness((hsl.lightness - 0.01).clamp(0.12, 0.90))
          .toColor(),
      right: hsl
          .withLightness((hsl.lightness - 0.12).clamp(0.08, 0.82))
          .toColor(),
    );
  }
}

/// Một phần con có hộp bao trên mặt sàn [worldRect] để sắp xếp thứ tự vẽ 3D.
class _Part {
  const _Part(this.worldRect, this.draw);

  final Rect worldRect;
  final VoidCallback draw;
}

/// Hệ trục cục bộ chuẩn hoá `u, v ∈ [-1, 1]` quanh tâm món nội thất, tự động xoay
/// theo `quarterTurns` để bảo đảm mọi hình học nằm gọn trong `item.footprint`.
class _LocalFrame {
  _LocalFrame({required this.item, required this.iso, required this.palette})
    : halfW = item.size.width / 2,
      halfD = item.size.height / 2,
      q = item.quarterTurns,
      variant = ((item.variant % 3) + 3) % 3;

  final OfficeFurniture item;
  final OfficeIsoPrimitives iso;
  final OfficePalette palette;
  final double halfW;
  final double halfD;
  final int q;
  final int variant;

  /// Mặt trước cục bộ (`v = +1`) hướng về phía camera ở `q = 0` và `q = 3`.
  bool get isFrontVisible => q == 0 || q == 3;

  /// Mặt sau cục bộ (`v = -1`) hướng về phía camera ở `q = 1` và `q = 2`.
  bool get isBackVisible => q == 1 || q == 2;

  IsoMaterial woodForVariant() => palette.woodFor(variant);

  /// Chuyển toạ độ cục bộ chuẩn hoá `(u, v) ∈ [-1, 1]²` sang toạ độ lưới `(gx, gy)`.
  Offset grid(double u, double v) {
    final lx = u * halfW;
    final ly = v * halfD;
    final (rx, ry) = switch (q) {
      1 => (-ly, lx),
      2 => (-lx, -ly),
      3 => (ly, -lx),
      _ => (lx, ly),
    };
    return Offset(item.gx + rx, item.gy + ry);
  }

  /// Chuyển điểm cục bộ `(u, v, z)` sang đỉnh lưới 3D.
  IsoPoint3 pt(double u, double v, double z) {
    final g = grid(u, v);
    return (x: g.dx, y: g.dy, z: z);
  }

  /// Chuyển hình chữ nhật cục bộ `[u0, u1] x [v0, v1]` sang [Rect] lưới sau xoay.
  Rect rect(double u0, double v0, double u1, double v1) {
    final a = grid(u0, v0);
    final b = grid(u1, v1);
    return Rect.fromLTRB(
      math.min(a.dx, b.dx),
      math.min(a.dy, b.dy),
      math.max(a.dx, b.dx),
      math.max(a.dy, b.dy),
    );
  }

  /// Quy đổi bán kính chuẩn hoá `(ru, rv)` sang bán kính theo trục `(gx, gy)` sau xoay.
  (double rx, double ry) radii(double ru, double rv) {
    final lx = ru * halfW;
    final ly = rv * halfD;
    return q.isOdd ? (ly, lx) : (lx, ly);
  }

  void box(
    Canvas canvas,
    double u0,
    double v0,
    double u1,
    double v1,
    double bottomZ,
    double topZ,
    IsoMaterial material, {
    bool stroke = true,
  }) {
    iso.drawBox(
      canvas,
      rect: rect(u0, v0, u1, v1),
      bottomZ: bottomZ,
      topZ: topZ,
      material: material,
      strokeColor: stroke ? palette.outline : null,
      strokeWidth: palette.outlineWidth,
    );
  }

  void cylinder(
    Canvas canvas,
    double u,
    double v,
    double ru,
    double rv,
    double bottomZ,
    double topZ,
    IsoMaterial material, {
    double topScale = 1.0,
    bool stroke = true,
  }) {
    final c = grid(u, v);
    final (rx, ry) = radii(ru, rv);
    iso.drawCylinder(
      canvas,
      cx: c.dx,
      cy: c.dy,
      rx: rx,
      ry: ry,
      topRx: rx * topScale,
      topRy: ry * topScale,
      bottomZ: bottomZ,
      topZ: topZ,
      material: material,
      strokeColor: stroke ? palette.outline : null,
      strokeWidth: palette.outlineWidth,
    );
  }

  void ellipse(
    Canvas canvas,
    double u,
    double v,
    double ru,
    double rv,
    double z,
    Color fill, {
    Color? stroke,
  }) {
    final c = grid(u, v);
    final (rx, ry) = radii(ru, rv);
    iso.drawEllipse(
      canvas,
      cx: c.dx,
      cy: c.dy,
      rx: rx,
      ry: ry,
      z: z,
      fill: fill,
      stroke: stroke,
      strokeWidth: palette.outlineWidth,
    );
  }

  void orb(
    Canvas canvas,
    double u,
    double v,
    double cz,
    double ru,
    double rv,
    double rz,
    IsoMaterial material,
  ) {
    final c = grid(u, v);
    final (rx, ry) = radii(ru, rv);
    iso.drawIsoOrb(
      canvas,
      cx: c.dx,
      cy: c.dy,
      cz: cz,
      rx: rx,
      ry: ry,
      rz: rz,
      material: material,
      strokeColor: palette.outline,
      strokeWidth: palette.outlineWidth * 0.85,
    );
  }

  void topQuad(
    Canvas canvas,
    double u0,
    double v0,
    double u1,
    double v1,
    double z,
    Color fill, {
    Color? stroke,
  }) {
    iso.drawFloorRect(
      canvas,
      rect(u0, v0, u1, v1),
      z: z,
      fill: fill,
      stroke: stroke,
      strokeWidth: palette.outlineWidth,
    );
  }

  void topLine(
    Canvas canvas,
    double u0,
    double v0,
    double u1,
    double v1,
    double z,
    Color color, {
    double width = 0.85,
  }) {
    final a = grid(u0, v0);
    final b = grid(u1, v1);
    iso.drawLine3D(
      canvas,
      a.dx,
      a.dy,
      z,
      b.dx,
      b.dy,
      z,
      color: color,
      strokeWidth: width,
    );
  }

  void line(
    Canvas canvas,
    double u0,
    double v0,
    double z0,
    double u1,
    double v1,
    double z1,
    Color color, {
    double width = 0.9,
  }) {
    final a = grid(u0, v0);
    final b = grid(u1, v1);
    iso.drawLine3D(
      canvas,
      a.dx,
      a.dy,
      z0,
      b.dx,
      b.dy,
      z1,
      color: color,
      strokeWidth: width,
    );
  }

  /// Vẽ tứ giác trang trí trên mặt trước cục bộ (`v = vFace`), chỉ hiển thị khi mặt trước nhìn thấy.
  void frontQuad(
    Canvas canvas,
    double u0,
    double u1,
    double vFace,
    double z0,
    double z1,
    Color fill, {
    Color? stroke,
  }) {
    if (!isFrontVisible) return;
    iso.drawQuad3D(
      canvas,
      pt(u0, vFace, z0),
      pt(u1, vFace, z0),
      pt(u1, vFace, z1),
      pt(u0, vFace, z1),
      fill: fill,
      stroke: stroke,
      strokeWidth: palette.outlineWidth * 0.85,
    );
  }

  /// Vẽ đường ngang trên mặt trước cục bộ (`v = vFace`).
  void frontLine(
    Canvas canvas,
    double u0,
    double u1,
    double vFace,
    double z,
    Color color, {
    double width = 0.9,
  }) {
    if (!isFrontVisible) return;
    line(canvas, u0, vFace, z, u1, vFace, z, color, width: width);
  }

  /// Vẽ tứ giác trang trí trên mặt sau cục bộ (`v = vFace`), chỉ hiển thị khi mặt sau nhìn thấy.
  void backQuad(
    Canvas canvas,
    double u0,
    double u1,
    double vFace,
    double z0,
    double z1,
    Color fill, {
    Color? stroke,
  }) {
    if (!isBackVisible) return;
    iso.drawQuad3D(
      canvas,
      pt(u0, vFace, z0),
      pt(u1, vFace, z0),
      pt(u1, vFace, z1),
      pt(u0, vFace, z1),
      fill: fill,
      stroke: stroke,
      strokeWidth: palette.outlineWidth * 0.85,
    );
  }

  /// Vẽ đường ngang trên mặt sau cục bộ (`v = vFace`).
  void backLine(
    Canvas canvas,
    double u0,
    double u1,
    double vFace,
    double z,
    Color color, {
    double width = 0.9,
  }) {
    if (!isBackVisible) return;
    line(canvas, u0, vFace, z, u1, vFace, z, color, width: width);
  }

  void shadowRect(Canvas canvas, double u0, double v0, double u1, double v1) {
    if (palette.highContrast) return;
    iso.drawContactShadow(
      canvas,
      rect(u0, v0, u1, v1),
      outerColor: palette.shadowOuter,
      innerColor: palette.shadowInner,
    );
  }

  void shadowEllipse(Canvas canvas, double u, double v, double ru, double rv) {
    if (palette.highContrast) return;
    final c = grid(u, v);
    final (rx, ry) = radii(ru, rv);
    iso.drawEllipseShadow(
      canvas,
      cx: c.dx,
      cy: c.dy,
      rx: rx,
      ry: ry,
      outerColor: palette.shadowOuter,
      innerColor: palette.shadowInner,
    );
  }

  /// Sắp xếp topo các phần con rời nhau trên mặt phẳng lưới để bảo đảm che khuất
  /// 3D chính xác ở cả 4 hướng xoay `quarterTurns`.
  void drawSorted(Canvas canvas, List<_Part> parts) {
    final n = parts.length;
    if (n == 0) return;
    if (n == 1) {
      parts[0].draw();
      return;
    }

    const eps = 1e-4;
    final adj = List<List<int>>.generate(n, (_) => <int>[]);
    final inDegree = List<int>.filled(n, 0);

    for (var i = 0; i < n; i++) {
      final ri = parts[i].worldRect;
      for (var j = 0; j < n; j++) {
        if (i == j) continue;
        final rj = parts[j].worldRect;
        final behindX = ri.right <= rj.left + eps && ri.top < rj.bottom - eps;
        final behindY = ri.bottom <= rj.top + eps && ri.left < rj.right - eps;
        if (behindX || behindY) {
          adj[i].add(j);
          inDegree[j]++;
        }
      }
    }

    final visited = List<bool>.filled(n, false);
    final depths = [
      for (final p in parts) p.worldRect.center.dx + p.worldRect.center.dy,
    ];

    for (var step = 0; step < n; step++) {
      var pick = -1;
      for (var i = 0; i < n; i++) {
        if (visited[i] || inDegree[i] != 0) continue;
        if (pick == -1 || depths[i] < depths[pick]) {
          pick = i;
        }
      }
      if (pick == -1) {
        // Fallback xác định nếu có hộp chồng nhẹ nhau.
        for (var i = 0; i < n; i++) {
          if (visited[i]) continue;
          if (pick == -1 || depths[i] < depths[pick]) {
            pick = i;
          }
        }
      }
      visited[pick] = true;
      parts[pick].draw();
      for (final next in adj[pick]) {
        inDegree[next]--;
      }
    }
  }
}
