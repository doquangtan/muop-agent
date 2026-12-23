import 'dart:typed_data';

import 'package:muop_agent/features/screen/domain/screen_entities.dart';

/// Ngưỡng bảo vệ bộ nhớ: xoá đệm nếu dòng byte lỗi vượt 8 MB mà không tách được gói
const _maxBufferBytes = 8 * 1024 * 1024;
const _initialCapacity = 256 * 1024;
const _headerBytes = 20;
const _tileHeaderBytes = 12;

/// Bộ tách gói nhị phân `"MUOP"` từ `GET /api/screen/tiles` (khung FULL 1080p hoặc các ô bẩn).
/// Dùng buffer mở rộng tuyến tính `O(N)` (không copy lại toàn bộ mảng trên mỗi gói TCP).
class TileStreamParser {
  Uint8List _buf = Uint8List(_initialCapacity);
  int _readPos = 0;
  int _writePos = 0;

  int get _available => _writePos - _readPos;

  void _append(List<int> chunk) {
    final needed = chunk.length;
    if (_buf.length - _writePos < needed) {
      // Dồn dữ liệu chưa đọc về đầu mảng nếu đủ chỗ
      final unread = _available;
      if (_buf.length - unread >= needed) {
        if (unread > 0) {
          _buf.setRange(0, unread, _buf, _readPos);
        }
        _readPos = 0;
        _writePos = unread;
      } else {
        var newCap = _buf.length * 2;
        while (newCap < unread + needed) {
          newCap *= 2;
        }
        final next = Uint8List(newCap);
        if (unread > 0) {
          next.setRange(0, unread, _buf, _readPos);
        }
        _buf = next;
        _readPos = 0;
        _writePos = unread;
      }
    }
    _buf.setRange(_writePos, _writePos + needed, chunk);
    _writePos += needed;
  }

  List<ScreenTileUpdate> push(List<int> chunk) {
    if (chunk.isEmpty) return const [];
    _append(chunk);

    final updates = <ScreenTileUpdate>[];

    while (_available >= _headerBytes) {
      // Đồng bộ theo magic "MUOP"
      if (_buf[_readPos] != 0x4D ||
          _buf[_readPos + 1] != 0x55 ||
          _buf[_readPos + 2] != 0x4F ||
          _buf[_readPos + 3] != 0x50) {
        final nextMagic = _findMagic(_buf, _readPos + 1, _writePos);
        if (nextMagic == -1) {
          // Giữ tối đa 3 byte cuối phòng magic bị cắt ngang giữa 2 chunk TCP
          _readPos = (_writePos - 3).clamp(_readPos, _writePos);
          break;
        }
        _readPos = nextMagic;
        if (_available < _headerBytes) break;
      }

      final bd = ByteData.sublistView(_buf, _readPos, _writePos);
      final kind = bd.getUint8(4);
      final width = bd.getUint16(6, Endian.big);
      final height = bd.getUint16(8, Endian.big);
      final seqHi = bd.getUint32(10, Endian.big);
      final seqLo = bd.getUint32(14, Endian.big);
      final seq = (seqHi * 4294967296) + seqLo;
      final tileCount = bd.getUint16(18, Endian.big);

      if ((kind != 1 && kind != 2) ||
          width == 0 ||
          height == 0 ||
          tileCount == 0) {
        _readPos += 4;
        continue;
      }

      var cursor = _readPos + _headerBytes;
      final tiles = <ScreenTile>[];
      var incomplete = false;

      for (var i = 0; i < tileCount; i++) {
        if (_writePos - cursor < _tileHeaderBytes) {
          incomplete = true;
          break;
        }
        final tbd = ByteData.sublistView(
          _buf,
          cursor,
          cursor + _tileHeaderBytes,
        );
        final x = tbd.getUint16(0, Endian.big);
        final y = tbd.getUint16(2, Endian.big);
        final tw = tbd.getUint16(4, Endian.big);
        final th = tbd.getUint16(6, Endian.big);
        final jpegLen = tbd.getUint32(8, Endian.big);
        final dataStart = cursor + _tileHeaderBytes;
        final dataEnd = dataStart + jpegLen;
        if (dataEnd > _writePos) {
          incomplete = true;
          break;
        }
        tiles.add(
          ScreenTile(
            x: x,
            y: y,
            width: tw,
            height: th,
            jpeg: Uint8List.fromList(_buf.sublist(dataStart, dataEnd)),
          ),
        );
        cursor = dataEnd;
      }

      if (incomplete) break;

      updates.add(
        ScreenTileUpdate(
          seq: seq,
          width: width,
          height: height,
          isFull: kind == 1,
          tiles: tiles,
        ),
      );
      _readPos = cursor;
    }

    if (_readPos == _writePos) {
      _readPos = 0;
      _writePos = 0;
    } else if (_available > _maxBufferBytes) {
      _readPos = 0;
      _writePos = 0;
    }

    return updates;
  }

  static int _findMagic(Uint8List data, int start, int end) {
    final limit = end - 3;
    for (var i = start; i < limit; i++) {
      if (data[i] == 0x4D &&
          data[i + 1] == 0x55 &&
          data[i + 2] == 0x4F &&
          data[i + 3] == 0x50) {
        return i;
      }
    }
    return -1;
  }
}
