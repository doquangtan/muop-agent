import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/screen/data/multipart_frame_parser.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/data/tile_stream_parser.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';

Uint8List _encodeTestTilePacket({
  required int seq,
  required int width,
  required int height,
  required bool isFull,
  required List<ScreenTile> tiles,
}) {
  final bodyLen = tiles.fold<int>(0, (s, t) => s + 12 + t.jpeg.length);
  final out = Uint8List(20 + bodyLen);
  final bd = ByteData.view(out.buffer);
  out.setRange(0, 4, [0x4D, 0x55, 0x4F, 0x50]); // MUOP
  bd.setUint8(4, isFull ? 1 : 2);
  bd.setUint16(6, width, Endian.big);
  bd.setUint16(8, height, Endian.big);
  bd.setUint32(10, seq ~/ 4294967296, Endian.big);
  bd.setUint32(14, seq % 4294967296, Endian.big);
  bd.setUint16(18, tiles.length, Endian.big);
  var cursor = 20;
  for (final t in tiles) {
    bd.setUint16(cursor, t.x, Endian.big);
    bd.setUint16(cursor + 2, t.y, Endian.big);
    bd.setUint16(cursor + 4, t.width, Endian.big);
    bd.setUint16(cursor + 6, t.height, Endian.big);
    bd.setUint32(cursor + 8, t.jpeg.length, Endian.big);
    out.setRange(cursor + 12, cursor + 12 + t.jpeg.length, t.jpeg);
    cursor += 12 + t.jpeg.length;
  }
  return out;
}

void main() {
  test('ScreenStatus đọc viewerUrl và các trường trạng thái', () {
    final s = ScreenStatus.fromJson({
      'streaming': true,
      'starting': false,
      'error': '',
      'height': 720,
      'viewerUrl': 'http://192.168.1.10:8788/',
    });
    expect(s.streaming, isTrue);
    expect(s.height, 720);
    expect(s.viewerUrl, 'http://192.168.1.10:8788/');
  });

  test('viewerUrl thay host bằng địa chỉ server đang kết nối', () {
    final repo = ScreenRepositoryImpl(
      SocketGateway(),
      baseUrlOf: () => 'http://10.0.0.7:8787',
    );
    expect(
      repo.viewerUrl('http://192.168.1.10:8788/'),
      'http://10.0.0.7:8788/',
    );
  });

  test('watchFrames lấy khung kế tiếp theo seq và dừng khi hủy', () async {
    final afters = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(() async {
      await for (final req in server) {
        if (req.uri.path == '/api/screen/stream') {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          continue;
        }
        final after = int.parse(req.uri.queryParameters['after'] ?? '0');
        afters.add('$after');
        if (after == 0) {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.set('x-frame-seq', '1')
            ..add([1, 2, 3]);
        } else if (after == 1) {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.set('x-frame-seq', '2')
            ..add([4]);
        } else {
          // Hết giờ đợi, không có khung mới
          req.response.statusCode = HttpStatus.noContent;
        }
        await req.response.close();
      }
    }());

    final repo = ScreenRepositoryImpl(
      SocketGateway(),
      baseUrlOf: () => 'http://127.0.0.1:${server.port}',
    );
    final frames = <ScreenFrame>[];
    final sub = repo.watchFrames().listen(frames.add);
    while (frames.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await sub.cancel();

    expect(frames.map((f) => f.seq), [1, 2]);
    expect(frames[0].jpeg, [1, 2, 3]);
    expect(frames[1].jpeg, [4]);
    // Yêu cầu sau khung 2 phải dừng: không gọi thêm sau khi hủy
    final count = afters.length;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(afters.length, lessThanOrEqualTo(count + 1));
    expect(afters.take(2), ['0', '1']);
  });

  test('MultipartFrameParser tách khung đúng cả khi chunk bị cắt lẻ byte', () {
    final parser = MultipartFrameParser();
    final raw = <int>[
      ...ascii.encode(
        '--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: 3\r\nX-Frame-Seq: 10\r\n\r\n',
      ),
      0xFF, 0xD8, 0xD9,
      ...ascii.encode(
        '\r\n--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: 2\r\nX-Frame-Seq: 11\r\n\r\n',
      ),
      0xAA, 0xBB,
      ...ascii.encode('\r\n'),
    ];
    final got = <ScreenFrame>[];
    for (final b in raw) {
      got.addAll(parser.push([b]));
    }
    expect(got.map((f) => f.seq), [10, 11]);
    expect(got[0].jpeg, [0xFF, 0xD8, 0xD9]);
    expect(got[1].jpeg, [0xAA, 0xBB]);
  });

  test('watchFrames ưu tiên luồng đẩy /api/screen/stream', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(() async {
      await for (final req in server) {
        if (req.uri.path != '/api/screen/stream') {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          continue;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'multipart/x-mixed-replace; boundary=muopframe',
        );
        req.response.add([
          ...ascii.encode(
            '--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: 3\r\nX-Frame-Seq: 5\r\n\r\n',
          ),
          1, 2, 3,
          ...ascii.encode('\r\n'),
        ]);
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        req.response.add([
          ...ascii.encode(
            '--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: 2\r\nX-Frame-Seq: 6\r\n\r\n',
          ),
          9, 8,
          ...ascii.encode('\r\n'),
        ]);
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await req.response.close();
      }
    }());

    final repo = ScreenRepositoryImpl(
      SocketGateway(),
      baseUrlOf: () => 'http://127.0.0.1:${server.port}',
      preferStream: true,
    );
    final frames = <ScreenFrame>[];
    final sub = repo.watchFrames().listen(frames.add);
    while (frames.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await sub.cancel();

    expect(frames.map((f) => f.seq), [5, 6]);
    expect(frames[0].jpeg, [1, 2, 3]);
    expect(frames[1].jpeg, [9, 8]);
  });

  test('TileStreamParser tách đúng gói MUOP FULL và TILES kể cả khi cắt lẻ từng byte', () {
    final pkt1 = _encodeTestTilePacket(
      seq: 1,
      width: 1920,
      height: 1080,
      isFull: true,
      tiles: [
        ScreenTile(
          x: 0,
          y: 0,
          width: 1920,
          height: 1080,
          jpeg: Uint8List.fromList([0xFF, 0xD8, 0x01, 0xFF, 0xD9]),
        ),
      ],
    );
    final pkt2 = _encodeTestTilePacket(
      seq: 2,
      width: 1920,
      height: 1080,
      isFull: false,
      tiles: [
        ScreenTile(
          x: 128,
          y: 256,
          width: 128,
          height: 128,
          jpeg: Uint8List.fromList([0xAA, 0xBB]),
        ),
      ],
    );

    final parser = TileStreamParser();
    final raw = <int>[0x00, 0x99, ...pkt1, ...pkt2];
    final got = <ScreenTileUpdate>[];
    for (final b in raw) {
      got.addAll(parser.push([b]));
    }
    expect(got.length, 2);
    expect(got[0].isFull, isTrue);
    expect((got[0].width, got[0].height, got[0].seq), (1920, 1080, 1));
    expect(got[0].tiles.single.jpeg, [0xFF, 0xD8, 0x01, 0xFF, 0xD9]);
    expect(got[1].isFull, isFalse);
    expect(got[1].seq, 2);
    expect((got[1].tiles.single.x, got[1].tiles.single.y), (128, 256));
    expect(got[1].tiles.single.jpeg, [0xAA, 0xBB]);
  });

  test('watchTileStream đọc trực tiếp /api/screen/tiles', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(() async {
      await for (final req in server) {
        if (req.uri.path != '/api/screen/tiles') {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          continue;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        req.response.add(
          _encodeTestTilePacket(
            seq: 10,
            width: 1920,
            height: 1080,
            isFull: true,
            tiles: [
              ScreenTile(
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
                jpeg: Uint8List.fromList([1, 2, 3]),
              ),
            ],
          ),
        );
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        req.response.add(
          _encodeTestTilePacket(
            seq: 11,
            width: 1920,
            height: 1080,
            isFull: false,
            tiles: [
              ScreenTile(
                x: 256,
                y: 128,
                width: 128,
                height: 128,
                jpeg: Uint8List.fromList([7, 8]),
              ),
            ],
          ),
        );
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await req.response.close();
      }
    }());

    final repo = ScreenRepositoryImpl(
      SocketGateway(),
      baseUrlOf: () => 'http://127.0.0.1:${server.port}',
      preferStream: true,
    );
    final updates = <ScreenTileUpdate>[];
    final sub = repo.watchTileStream().listen(updates.add);
    while (updates.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await sub.cancel();

    expect(updates.map((u) => u.seq), [10, 11]);
    expect(updates[0].isFull, isTrue);
    expect(updates[1].isFull, isFalse);
    expect(updates[1].tiles.single.x, 256);
  });
}
