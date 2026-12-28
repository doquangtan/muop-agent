import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/server_files/data/server_files_repository_impl.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/sftp/data/local_sftp.dart';
import 'package:muop_agent/features/sftp/data/sftp_transfers.dart';
import 'package:muop_agent/features/sftp/domain/sftp_repository.dart';

class _UnusedSftpRepo implements SftpRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Không dùng SFTP trong bài test này');
}

HttpReply _jsonReply(Map<String, dynamic> body, {int status = 200}) {
  return HttpReply(status, Uint8List.fromList(utf8.encode(jsonEncode(body))));
}

ServerFilesRepositoryImpl _repoWith(ServerFilesHttpRequest request) {
  final sftp = _UnusedSftpRepo();
  return ServerFilesRepositoryImpl(
    LocalSftp(sftp),
    SftpTransfers(sftp),
    request: request,
  );
}

void main() {
  group('ServerFileReadResponse', () {
    test('đọc đầy đủ mtimeMs và truncated', () {
      final res = ServerFileReadResponse.fromJson({
        'ok': true,
        'path': '/ws/a.dart',
        'name': 'a.dart',
        'size': 2048,
        'isBinary': false,
        'isImage': false,
        'content': 'void main() {}',
        'gitDiff': '',
        'mtimeMs': 1735400000123,
        'truncated': true,
      });

      expect(res.ok, isTrue);
      expect(res.mtimeMs, 1735400000123);
      expect(res.truncated, isTrue);
    });

    test('thiếu mtimeMs và truncated thì dùng mặc định 0 và false', () {
      final res = ServerFileReadResponse.fromJson({
        'ok': true,
        'path': '/ws/b.txt',
        'name': 'b.txt',
      });

      expect(res.ok, isTrue);
      expect(res.mtimeMs, 0);
      expect(res.truncated, isFalse);
      expect(res.size, 0);
    });

    test('readServerFile truyền mtimeMs và truncated từ fake HTTP', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'GET');
        expect(uri.path, '/api/files/read');
        expect(uri.queryParameters['path'], '/ws/main.dart');
        return _jsonReply({
          'ok': true,
          'path': '/ws/main.dart',
          'name': 'main.dart',
          'size': 123,
          'isBinary': false,
          'content': 'print(1);',
          'gitDiff': '',
          'mtimeMs': 1735400111222,
          'truncated': true,
        });
      });

      final res = await repo.readServerFile(
        address: 'http://127.0.0.1:8787',
        path: '/ws/main.dart',
      );
      expect(res.ok, isTrue);
      expect(res.mtimeMs, 1735400111222);
      expect(res.truncated, isTrue);
    });
  });

  group('ServerFileOpResult.fromJson', () {
    test('parse thành công đầy đủ trường', () {
      final res = ServerFileOpResult.fromJson({
        'ok': true,
        'path': '/ws/notes.md',
        'size': 42,
        'mtimeMs': 1735400000999,
        'trashed': true,
        'conflict': false,
        'error': '',
        'errorCode': '',
      });

      expect(res.ok, isTrue);
      expect(res.path, '/ws/notes.md');
      expect(res.size, 42);
      expect(res.mtimeMs, 1735400000999);
      expect(res.trashed, isTrue);
      expect(res.conflict, isFalse);
      expect(res.error, isEmpty);
      expect(res.errorCode, isEmpty);
    });

    test('parse an toàn khi thiếu toàn bộ trường', () {
      final res = ServerFileOpResult.fromJson(const {});

      expect(res.ok, isFalse);
      expect(res.path, '');
      expect(res.error, '');
      expect(res.errorCode, '');
      expect(res.conflict, isFalse);
      expect(res.trashed, isFalse);
      expect(res.size, 0);
      expect(res.mtimeMs, 0);
    });

    test('parse conflict và trash_unavailable', () {
      final conflict = ServerFileOpResult.fromJson({
        'ok': false,
        'path': '/ws/a.dart',
        'error': 'Tệp đã thay đổi trên máy chủ',
        'errorCode': 'conflict',
        'conflict': true,
        'mtimeMs': 1735400222333,
      });
      expect(conflict.ok, isFalse);
      expect(conflict.conflict, isTrue);
      expect(conflict.errorCode, 'conflict');
      expect(conflict.mtimeMs, 1735400222333);

      final trash = ServerFileOpResult.fromJson({
        'ok': false,
        'path': '/ws/old.txt',
        'error': 'Máy chủ không có thùng rác',
        'errorCode': 'trash_unavailable',
        'trashed': false,
      });
      expect(trash.ok, isFalse);
      expect(trash.errorCode, 'trash_unavailable');
      expect(trash.trashed, isFalse);
    });

    test('parse rename dùng trường to khi thiếu path', () {
      final renamed = ServerFileOpResult.fromJson({
        'ok': true,
        'from': '/ws/a.txt',
        'to': '/ws/b.txt',
      });
      expect(renamed.ok, isTrue);
      expect(renamed.path, '/ws/b.txt');
    });
  });

  group('ServerFilesRepositoryImpl file ops', () {
    test('writeServerFile gửi payload đúng và parse thành công', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'POST');
        expect(uri.path, '/api/files/write');
        expect(json, {
          'path': '/ws/a.txt',
          'content': 'xin chào',
          'expectedMtimeMs': 1000,
          'create': false,
        });
        return _jsonReply({
          'ok': true,
          'path': '/ws/a.txt',
          'size': 10,
          'mtimeMs': 2000,
          'conflict': false,
        });
      });

      final res = await repo.writeServerFile(
        address: 'http://127.0.0.1:8787',
        path: '/ws/a.txt',
        content: 'xin chào',
        expectedMtimeMs: 1000,
      );
      expect(res.ok, isTrue);
      expect(res.path, '/ws/a.txt');
      expect(res.size, 10);
      expect(res.mtimeMs, 2000);
      expect(res.conflict, isFalse);
    });

    test(
      'writeServerFile khi không truyền expectedMtimeMs và gặp conflict',
      () async {
        final repo = _repoWith((
          method,
          uri, {
          json,
          timeout = const Duration(seconds: 15),
        }) async {
          final body = json as Map<String, dynamic>;
          expect(body.containsKey('expectedMtimeMs'), isFalse);
          expect(body['create'], isTrue);
          return _jsonReply({
            'ok': false,
            'path': '/ws/a.txt',
            'error': 'Xung đột phiên bản',
            'errorCode': 'conflict',
            'conflict': true,
            'mtimeMs': 3000,
          });
        });

        final res = await repo.writeServerFile(
          address: 'http://127.0.0.1:8787',
          path: '/ws/a.txt',
          content: 'abc',
          create: true,
        );
        expect(res.ok, isFalse);
        expect(res.conflict, isTrue);
        expect(res.errorCode, 'conflict');
        expect(res.mtimeMs, 3000);
      },
    );

    test('writeServerFile gửi createOnly và giữ mã lỗi exists', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'POST');
        expect(uri.path, '/api/files/write');
        expect(json, {
          'path': '/ws/a.txt',
          'content': 'bản nháp',
          'create': true,
          'createOnly': true,
        });
        return _jsonReply({
          'ok': false,
          'path': '/ws/a.txt',
          'errorCode': 'exists',
        });
      });

      final res = await repo.writeServerFile(
        address: 'http://127.0.0.1:8787',
        path: '/ws/a.txt',
        content: 'bản nháp',
        create: true,
        createOnly: true,
      );
      expect(res.ok, isFalse);
      expect(res.errorCode, 'exists');
    });

    test('createServerPath gửi kind file/dir đúng', () async {
      final captured = <Map<String, dynamic>>[];
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'POST');
        expect(uri.path, '/api/files/create');
        final body = Map<String, dynamic>.from(json as Map);
        captured.add(body);
        return _jsonReply({'ok': true, 'path': body['path']});
      });

      final fileRes = await repo.createServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/new.dart',
        isDirectory: false,
      );
      final dirRes = await repo.createServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/new_dir',
        isDirectory: true,
      );

      expect(captured[0], {'path': '/ws/new.dart', 'kind': 'file'});
      expect(captured[1], {'path': '/ws/new_dir', 'kind': 'dir'});
      expect(fileRes.ok, isTrue);
      expect(dirRes.ok, isTrue);
    });

    test('renameServerPath gửi from/to đúng', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'POST');
        expect(uri.path, '/api/files/rename');
        expect(json, {'from': '/ws/old.dart', 'to': '/ws/new.dart'});
        return _jsonReply({
          'ok': true,
          'from': '/ws/old.dart',
          'to': '/ws/new.dart',
        });
      });

      final res = await repo.renameServerPath(
        address: 'http://127.0.0.1:8787',
        from: '/ws/old.dart',
        to: '/ws/new.dart',
      );
      expect(res.ok, isTrue);
      expect(res.path, '/ws/new.dart');
    });

    test('deleteServerPath hỗ trợ trash_unavailable và permanent', () async {
      var permanentSeen = false;
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        expect(method, 'POST');
        expect(uri.path, '/api/files/delete');
        final body = json as Map<String, dynamic>;
        permanentSeen = body['permanent'] == true;
        if (!permanentSeen) {
          return _jsonReply({
            'ok': false,
            'path': body['path'],
            'trashed': false,
            'error': 'Không có thùng rác',
            'errorCode': 'trash_unavailable',
          });
        }
        return _jsonReply({'ok': true, 'path': body['path'], 'trashed': false});
      });

      final soft = await repo.deleteServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/tmp.txt',
      );
      expect(soft.ok, isFalse);
      expect(soft.errorCode, 'trash_unavailable');
      expect(soft.trashed, isFalse);

      final hard = await repo.deleteServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/tmp.txt',
        permanent: true,
      );
      expect(hard.ok, isTrue);
      expect(permanentSeen, isTrue);
    });

    test('lỗi mạng không ném exception mà trả errorCode network', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        throw TimeoutException('Hết thời gian chờ');
      });

      final res = await repo.writeServerFile(
        address: 'http://127.0.0.1:8787',
        path: '/ws/a.txt',
        content: 'data',
      );
      expect(res.ok, isFalse);
      expect(res.errorCode, 'network');
      expect(res.path, '/ws/a.txt');
      expect(res.error, contains('Không kết nối được máy chủ'));
    });

    test('JSON hỏng hoặc phản hồi rỗng trả errorCode network', () async {
      final badJsonRepo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        return HttpReply(200, Uint8List.fromList(utf8.encode('{invalid-json')));
      });
      final badRes = await badJsonRepo.createServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/x.txt',
        isDirectory: false,
      );
      expect(badRes.ok, isFalse);
      expect(badRes.errorCode, 'network');
      expect(badRes.error, contains('Không kết nối được máy chủ'));

      final emptyRepo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        return HttpReply(502, Uint8List(0));
      });
      final emptyRes = await emptyRepo.deleteServerPath(
        address: 'http://127.0.0.1:8787',
        path: '/ws/x.txt',
      );
      expect(emptyRes.ok, isFalse);
      expect(emptyRes.errorCode, 'network');
      expect(emptyRes.error, contains('Không kết nối được máy chủ'));
    });

    test('phản hồi JSON thiếu trường vẫn parse an toàn', () async {
      final repo = _repoWith((
        method,
        uri, {
        json,
        timeout = const Duration(seconds: 15),
      }) async {
        return _jsonReply({});
      });
      final res = await repo.renameServerPath(
        address: 'http://127.0.0.1:8787',
        from: '/ws/a',
        to: '/ws/b',
      );
      expect(res.ok, isFalse);
      expect(res.path, '/ws/b');
      expect(res.errorCode, '');
      expect(res.conflict, isFalse);
      expect(res.trashed, isFalse);
    });
  });
}
