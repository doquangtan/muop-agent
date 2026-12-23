import 'package:flutter/services.dart';

/// Đổi phím phần cứng/logic của Flutter sang tên phím chuẩn W3C (`KeyA`, `Enter`, `ControlLeft`, ...)
/// khớp với bảng ánh xạ ở Rust server (`server/src/screen/input.rs`).
String? remoteKeyName(
  PhysicalKeyboardKey physical,
  LogicalKeyboardKey logical,
) {
  final byPhysical = _physicalKeyMap[physical];
  if (byPhysical != null) return byPhysical;
  return _logicalKeyMap[logical];
}

/// Đọc kích thước `(width, height)` từ tiêu đề SOF của ảnh JPEG để tính đúng tỉ lệ khung hình.
({int width, int height})? parseJpegDimensions(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  var p = 2;
  final n = bytes.length;
  while (p < n) {
    if (bytes[p] != 0xFF) return null;
    while (p < n && bytes[p] == 0xFF) {
      p++;
    }
    if (p >= n) return null;
    final code = bytes[p++];
    if (code == 0xD9 || code == 0xDA) return null;
    if (code == 0x01 || (code >= 0xD0 && code <= 0xD7)) continue;
    if (p + 2 > n) return null;
    final len = (bytes[p] << 8) | bytes[p + 1];
    if (len < 2 || p + len > n) return null;
    final isSof =
        (code >= 0xC0 && code <= 0xC3) ||
        (code >= 0xC5 && code <= 0xC7) ||
        (code >= 0xC9 && code <= 0xCB) ||
        (code >= 0xCD && code <= 0xCF);
    if (isSof && len >= 7) {
      final h = (bytes[p + 3] << 8) | bytes[p + 4];
      final w = (bytes[p + 5] << 8) | bytes[p + 6];
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }
    p += len;
  }
  return null;
}

final Map<PhysicalKeyboardKey, String> _physicalKeyMap = {
  PhysicalKeyboardKey.escape: 'Escape',
  PhysicalKeyboardKey.digit1: 'Digit1',
  PhysicalKeyboardKey.digit2: 'Digit2',
  PhysicalKeyboardKey.digit3: 'Digit3',
  PhysicalKeyboardKey.digit4: 'Digit4',
  PhysicalKeyboardKey.digit5: 'Digit5',
  PhysicalKeyboardKey.digit6: 'Digit6',
  PhysicalKeyboardKey.digit7: 'Digit7',
  PhysicalKeyboardKey.digit8: 'Digit8',
  PhysicalKeyboardKey.digit9: 'Digit9',
  PhysicalKeyboardKey.digit0: 'Digit0',
  PhysicalKeyboardKey.minus: 'Minus',
  PhysicalKeyboardKey.equal: 'Equal',
  PhysicalKeyboardKey.backspace: 'Backspace',
  PhysicalKeyboardKey.tab: 'Tab',
  PhysicalKeyboardKey.keyQ: 'KeyQ',
  PhysicalKeyboardKey.keyW: 'KeyW',
  PhysicalKeyboardKey.keyE: 'KeyE',
  PhysicalKeyboardKey.keyR: 'KeyR',
  PhysicalKeyboardKey.keyT: 'KeyT',
  PhysicalKeyboardKey.keyY: 'KeyY',
  PhysicalKeyboardKey.keyU: 'KeyU',
  PhysicalKeyboardKey.keyI: 'KeyI',
  PhysicalKeyboardKey.keyO: 'KeyO',
  PhysicalKeyboardKey.keyP: 'KeyP',
  PhysicalKeyboardKey.bracketLeft: 'BracketLeft',
  PhysicalKeyboardKey.bracketRight: 'BracketRight',
  PhysicalKeyboardKey.enter: 'Enter',
  PhysicalKeyboardKey.controlLeft: 'ControlLeft',
  PhysicalKeyboardKey.keyA: 'KeyA',
  PhysicalKeyboardKey.keyS: 'KeyS',
  PhysicalKeyboardKey.keyD: 'KeyD',
  PhysicalKeyboardKey.keyF: 'KeyF',
  PhysicalKeyboardKey.keyG: 'KeyG',
  PhysicalKeyboardKey.keyH: 'KeyH',
  PhysicalKeyboardKey.keyJ: 'KeyJ',
  PhysicalKeyboardKey.keyK: 'KeyK',
  PhysicalKeyboardKey.keyL: 'KeyL',
  PhysicalKeyboardKey.semicolon: 'Semicolon',
  PhysicalKeyboardKey.quote: 'Quote',
  PhysicalKeyboardKey.backquote: 'Backquote',
  PhysicalKeyboardKey.shiftLeft: 'ShiftLeft',
  PhysicalKeyboardKey.backslash: 'Backslash',
  PhysicalKeyboardKey.keyZ: 'KeyZ',
  PhysicalKeyboardKey.keyX: 'KeyX',
  PhysicalKeyboardKey.keyC: 'KeyC',
  PhysicalKeyboardKey.keyV: 'KeyV',
  PhysicalKeyboardKey.keyB: 'KeyB',
  PhysicalKeyboardKey.keyN: 'KeyN',
  PhysicalKeyboardKey.keyM: 'KeyM',
  PhysicalKeyboardKey.comma: 'Comma',
  PhysicalKeyboardKey.period: 'Period',
  PhysicalKeyboardKey.slash: 'Slash',
  PhysicalKeyboardKey.shiftRight: 'ShiftRight',
  PhysicalKeyboardKey.numpadMultiply: 'NumpadMultiply',
  PhysicalKeyboardKey.altLeft: 'AltLeft',
  PhysicalKeyboardKey.space: 'Space',
  PhysicalKeyboardKey.capsLock: 'CapsLock',
  PhysicalKeyboardKey.f1: 'F1',
  PhysicalKeyboardKey.f2: 'F2',
  PhysicalKeyboardKey.f3: 'F3',
  PhysicalKeyboardKey.f4: 'F4',
  PhysicalKeyboardKey.f5: 'F5',
  PhysicalKeyboardKey.f6: 'F6',
  PhysicalKeyboardKey.f7: 'F7',
  PhysicalKeyboardKey.f8: 'F8',
  PhysicalKeyboardKey.f9: 'F9',
  PhysicalKeyboardKey.f10: 'F10',
  PhysicalKeyboardKey.numLock: 'NumLock',
  PhysicalKeyboardKey.scrollLock: 'ScrollLock',
  PhysicalKeyboardKey.numpad7: 'Numpad7',
  PhysicalKeyboardKey.numpad8: 'Numpad8',
  PhysicalKeyboardKey.numpad9: 'Numpad9',
  PhysicalKeyboardKey.numpadSubtract: 'NumpadSubtract',
  PhysicalKeyboardKey.numpad4: 'Numpad4',
  PhysicalKeyboardKey.numpad5: 'Numpad5',
  PhysicalKeyboardKey.numpad6: 'Numpad6',
  PhysicalKeyboardKey.numpadAdd: 'NumpadAdd',
  PhysicalKeyboardKey.numpad1: 'Numpad1',
  PhysicalKeyboardKey.numpad2: 'Numpad2',
  PhysicalKeyboardKey.numpad3: 'Numpad3',
  PhysicalKeyboardKey.numpad0: 'Numpad0',
  PhysicalKeyboardKey.numpadDecimal: 'NumpadDecimal',
  PhysicalKeyboardKey.f11: 'F11',
  PhysicalKeyboardKey.f12: 'F12',
  PhysicalKeyboardKey.numpadEnter: 'NumpadEnter',
  PhysicalKeyboardKey.controlRight: 'ControlRight',
  PhysicalKeyboardKey.numpadDivide: 'NumpadDivide',
  PhysicalKeyboardKey.printScreen: 'PrintScreen',
  PhysicalKeyboardKey.altRight: 'AltRight',
  PhysicalKeyboardKey.home: 'Home',
  PhysicalKeyboardKey.arrowUp: 'ArrowUp',
  PhysicalKeyboardKey.pageUp: 'PageUp',
  PhysicalKeyboardKey.arrowLeft: 'ArrowLeft',
  PhysicalKeyboardKey.arrowRight: 'ArrowRight',
  PhysicalKeyboardKey.end: 'End',
  PhysicalKeyboardKey.arrowDown: 'ArrowDown',
  PhysicalKeyboardKey.pageDown: 'PageDown',
  PhysicalKeyboardKey.insert: 'Insert',
  PhysicalKeyboardKey.delete: 'Delete',
  PhysicalKeyboardKey.audioVolumeMute: 'AudioVolumeMute',
  PhysicalKeyboardKey.audioVolumeDown: 'AudioVolumeDown',
  PhysicalKeyboardKey.audioVolumeUp: 'AudioVolumeUp',
  PhysicalKeyboardKey.pause: 'Pause',
  PhysicalKeyboardKey.metaLeft: 'MetaLeft',
  PhysicalKeyboardKey.metaRight: 'MetaRight',
  PhysicalKeyboardKey.contextMenu: 'ContextMenu',
};

final Map<LogicalKeyboardKey, String> _logicalKeyMap = {
  LogicalKeyboardKey.escape: 'Escape',
  LogicalKeyboardKey.enter: 'Enter',
  LogicalKeyboardKey.backspace: 'Backspace',
  LogicalKeyboardKey.tab: 'Tab',
  LogicalKeyboardKey.space: 'Space',
  LogicalKeyboardKey.delete: 'Delete',
  LogicalKeyboardKey.insert: 'Insert',
  LogicalKeyboardKey.home: 'Home',
  LogicalKeyboardKey.end: 'End',
  LogicalKeyboardKey.pageUp: 'PageUp',
  LogicalKeyboardKey.pageDown: 'PageDown',
  LogicalKeyboardKey.arrowUp: 'ArrowUp',
  LogicalKeyboardKey.arrowDown: 'ArrowDown',
  LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
  LogicalKeyboardKey.arrowRight: 'ArrowRight',
  LogicalKeyboardKey.shiftLeft: 'ShiftLeft',
  LogicalKeyboardKey.shiftRight: 'ShiftRight',
  LogicalKeyboardKey.shift: 'ShiftLeft',
  LogicalKeyboardKey.controlLeft: 'ControlLeft',
  LogicalKeyboardKey.controlRight: 'ControlRight',
  LogicalKeyboardKey.control: 'ControlLeft',
  LogicalKeyboardKey.altLeft: 'AltLeft',
  LogicalKeyboardKey.altRight: 'AltRight',
  LogicalKeyboardKey.alt: 'AltLeft',
  LogicalKeyboardKey.metaLeft: 'MetaLeft',
  LogicalKeyboardKey.metaRight: 'MetaRight',
  LogicalKeyboardKey.meta: 'MetaLeft',
  LogicalKeyboardKey.capsLock: 'CapsLock',
  LogicalKeyboardKey.f1: 'F1',
  LogicalKeyboardKey.f2: 'F2',
  LogicalKeyboardKey.f3: 'F3',
  LogicalKeyboardKey.f4: 'F4',
  LogicalKeyboardKey.f5: 'F5',
  LogicalKeyboardKey.f6: 'F6',
  LogicalKeyboardKey.f7: 'F7',
  LogicalKeyboardKey.f8: 'F8',
  LogicalKeyboardKey.f9: 'F9',
  LogicalKeyboardKey.f10: 'F10',
  LogicalKeyboardKey.f11: 'F11',
  LogicalKeyboardKey.f12: 'F12',
  LogicalKeyboardKey.keyA: 'KeyA',
  LogicalKeyboardKey.keyB: 'KeyB',
  LogicalKeyboardKey.keyC: 'KeyC',
  LogicalKeyboardKey.keyD: 'KeyD',
  LogicalKeyboardKey.keyE: 'KeyE',
  LogicalKeyboardKey.keyF: 'KeyF',
  LogicalKeyboardKey.keyG: 'KeyG',
  LogicalKeyboardKey.keyH: 'KeyH',
  LogicalKeyboardKey.keyI: 'KeyI',
  LogicalKeyboardKey.keyJ: 'KeyJ',
  LogicalKeyboardKey.keyK: 'KeyK',
  LogicalKeyboardKey.keyL: 'KeyL',
  LogicalKeyboardKey.keyM: 'KeyM',
  LogicalKeyboardKey.keyN: 'KeyN',
  LogicalKeyboardKey.keyO: 'KeyO',
  LogicalKeyboardKey.keyP: 'KeyP',
  LogicalKeyboardKey.keyQ: 'KeyQ',
  LogicalKeyboardKey.keyR: 'KeyR',
  LogicalKeyboardKey.keyS: 'KeyS',
  LogicalKeyboardKey.keyT: 'KeyT',
  LogicalKeyboardKey.keyU: 'KeyU',
  LogicalKeyboardKey.keyV: 'KeyV',
  LogicalKeyboardKey.keyW: 'KeyW',
  LogicalKeyboardKey.keyX: 'KeyX',
  LogicalKeyboardKey.keyY: 'KeyY',
  LogicalKeyboardKey.keyZ: 'KeyZ',
  LogicalKeyboardKey.digit0: 'Digit0',
  LogicalKeyboardKey.digit1: 'Digit1',
  LogicalKeyboardKey.digit2: 'Digit2',
  LogicalKeyboardKey.digit3: 'Digit3',
  LogicalKeyboardKey.digit4: 'Digit4',
  LogicalKeyboardKey.digit5: 'Digit5',
  LogicalKeyboardKey.digit6: 'Digit6',
  LogicalKeyboardKey.digit7: 'Digit7',
  LogicalKeyboardKey.digit8: 'Digit8',
  LogicalKeyboardKey.digit9: 'Digit9',
};
