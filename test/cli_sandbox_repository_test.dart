import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/accounts_common/data/cli_sandbox_repository.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/quota/data/quota_repository_impl.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Một lần gọi REST đã ghi lại.
class _Call {
  _Call(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

/// REST giả: ghi lại lời gọi và trả đúng một phản hồi định sẵn.
class _FakeRest {
  _FakeRest(this.status, this.reply);
  int status;
  Map<String, dynamic> reply;
  Object? throwError;
  final calls = <_Call>[];

  Future<(int, Map<String, dynamic>)> call(
    String address,
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    calls.add(_Call(method, path, body));
    final error = throwError;
    if (error != null) throw error;
    return (status, reply);
  }
}

const _addr = 'http://127.0.0.1:8787';

void main() {
  group('CliSandboxAccount.fromJson', () {
    test('JSON mới đủ trường', () {
      final a = CliSandboxAccount.fromJson({
        'id': 'sb-1',
        'label': 'Phụ',
        'provider': 'claude-cli',
        'loggedIn': true,
        'email': 'a@b.c',
        'plan': 'pro',
        'shareGit': true,
        'shareSsh': true,
        'processRunning': true,
        'supported': true,
      });
      expect(a.id, 'sb-1');
      expect(a.label, 'Phụ');
      expect(a.provider, 'claude-cli');
      expect(a.loggedIn, isTrue);
      expect(a.email, 'a@b.c');
      expect(a.plan, 'pro');
      expect(a.shareGit, isTrue);
      expect(a.shareSsh, isTrue);
      expect(a.processRunning, isTrue);
      expect(a.supported, isTrue);
    });

    test('JSON cũ thiếu trường dùng giá trị mặc định an toàn', () {
      final a = CliSandboxAccount.fromJson({'id': 'sb-2', 'label': 'X'});
      expect(a.provider, '');
      expect(a.loggedIn, isFalse);
      expect(a.email, '');
      expect(a.shareGit, isFalse);
      expect(a.shareSsh, isFalse);
      expect(a.processRunning, isFalse);
      expect(a.supported, isTrue);
    });

    test('hubRunning cũ vẫn được hiểu là processRunning', () {
      final a = CliSandboxAccount.fromJson({'id': 'sb-3', 'hubRunning': true});
      expect(a.processRunning, isTrue);
    });

    test('supported=false được giữ nguyên', () {
      final a = CliSandboxAccount.fromJson({'id': 'sb-4', 'supported': false});
      expect(a.supported, isFalse);
    });

    test('copyWith chỉ đổi trường được chỉ định', () {
      const a = CliSandboxAccount(id: 'sb-5', label: 'A', email: 'e');
      final b = a.copyWith(shareGit: true);
      expect(b.shareGit, isTrue);
      expect(b.id, 'sb-5');
      expect(b.email, 'e');
    });
  });

  group('CliSandboxAvailability / provider', () {
    test('availability không hỗ trợ kèm lý do', () {
      final v = CliSandboxAvailability.fromJson({
        'supported': false,
        'bwrapPath': '',
        'reason': 'Sandbox chỉ hỗ trợ Linux',
      });
      expect(v.supported, isFalse);
      expect(v.isNonLinuxServer, isTrue);
    });

    test('CliSandboxProvider.tryParse nhận cả bí danh', () {
      expect(
        CliSandboxProvider.tryParse('claude-cli'),
        CliSandboxProvider.claude,
      );
      expect(CliSandboxProvider.tryParse('claude'), CliSandboxProvider.claude);
      expect(CliSandboxProvider.tryParse('codex'), CliSandboxProvider.codex);
      expect(CliSandboxProvider.tryParse('agy'), isNull);
    });
  });

  group('CliSandboxRepositoryImpl URL và body', () {
    test('Claude: availability, list, create, rename, delete', () async {
      final rest = _FakeRest(200, {
        'items': [
          {'id': 'sb-1', 'label': 'A'},
          'rác',
          {'id': 'sb-2', 'label': 'B', 'loggedIn': true},
        ],
      });
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.claude,
        request: rest.call,
      );

      await repo.fetchAvailability(_addr);
      final list = await repo.listAccounts(_addr);
      expect(list.ok, isTrue);
      expect(list.data!.map((e) => e.id), ['sb-1', 'sb-2']);

      rest.reply = {'id': 'sb-9', 'label': 'Mới'};
      final created = await repo.createAccount(_addr, 'Mới');
      expect(created.data!.id, 'sb-9');
      await repo.renameAccount(_addr, 'sb-9', 'Tên khác');
      rest.reply = {'ok': true, 'id': 'sb-9'};
      final deleted = await repo.deleteAccount(_addr, 'sb-9');
      expect(deleted.ok, isTrue);

      expect(rest.calls.map((c) => '${c.method} ${c.path}').toList(), [
        'GET /api/claude/sandbox',
        'GET /api/claude/sandbox/accounts',
        'POST /api/claude/sandbox/accounts',
        'PATCH /api/claude/sandbox/accounts/sb-9',
        'DELETE /api/claude/sandbox/accounts/sb-9',
      ]);
      expect(rest.calls[2].body, {'label': 'Mới'});
      expect(rest.calls[3].body, {'label': 'Tên khác'});
    });

    test('Codex dùng đường dẫn /api/codex/sandbox', () async {
      final rest = _FakeRest(200, {'supported': true});
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.codex,
        request: rest.call,
      );
      final r = await repo.fetchAvailability(_addr);
      expect(r.data!.supported, isTrue);
      await repo.listAccounts(_addr);
      expect(rest.calls[0].path, '/api/codex/sandbox');
      expect(rest.calls[1].path, '/api/codex/sandbox/accounts');
      expect(repo.provider.key, 'codex');
    });

    test('id có ký tự đặc biệt được mã hóa trong URL', () async {
      final rest = _FakeRest(200, {'id': 'x'});
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.codex,
        request: rest.call,
      );
      await repo.deleteAccount(_addr, 'a/b c');
      expect(rest.calls.single.path, '/api/codex/sandbox/accounts/a%2Fb%20c');
    });

    test(
      'setSharing chỉ gửi cờ được chọn; không có cờ thì báo lỗi không gọi mạng',
      () async {
        final rest = _FakeRest(200, {'id': 'sb-1', 'shareGit': true});
        final repo = CliSandboxRepositoryImpl(
          CliSandboxProvider.claude,
          request: rest.call,
        );
        final ok = await repo.setSharing(_addr, 'sb-1', shareGit: true);
        expect(ok.data!.shareGit, isTrue);
        expect(rest.calls.single.method, 'PATCH');
        expect(rest.calls.single.body, {'shareGit': true});

        final none = await repo.setSharing(_addr, 'sb-1');
        expect(none.ok, isFalse);
        expect(none.error, isNotEmpty);
        expect(rest.calls.length, 1);
      },
    );

    test(
      'lỗi server: lấy error tiếng Việt; ok=false ở HTTP 200 cũng là lỗi',
      () async {
        final rest = _FakeRest(409, {
          'ok': false,
          'error': 'Đang có lượt chạy',
        });
        final repo = CliSandboxRepositoryImpl(
          CliSandboxProvider.claude,
          request: rest.call,
        );
        final r = await repo.deleteAccount(_addr, 'sb-1');
        expect(r.ok, isFalse);
        expect(r.error, 'Đang có lượt chạy');

        rest
          ..status = 500
          ..reply = {};
        final r2 = await repo.listAccounts(_addr);
        expect(r2.error, contains('HTTP 500'));

        rest
          ..status = 200
          ..reply = {'ok': false, 'error': 'Từ chối'};
        expect((await repo.renameAccount(_addr, 'sb-1', 'x')).error, 'Từ chối');
      },
    );

    test('lỗi mạng không ném ra ngoài', () async {
      final rest = _FakeRest(200, {})..throwError = Exception('đứt');
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.claude,
        request: rest.call,
      );
      final r = await repo.listAccounts(_addr);
      expect(r.ok, isFalse);
      expect(r.error, contains('Không kết nối được máy chủ'));
    });

    test('tài khoản của conversation: GET query và PUT body', () async {
      final rest = _FakeRest(200, {
        'ok': true,
        'conversationId': 'c 1',
        'provider': 'claude-cli',
        'accountId': 'sb-1',
      });
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.claude,
        request: rest.call,
      );
      final got = await repo.getConversationAccount(_addr, 'c 1');
      expect(got.data!.accountId, 'sb-1');
      expect(got.data!.isMain, isFalse);
      expect(rest.calls.last.method, 'GET');
      expect(rest.calls.last.path, '/api/conversation/cli-account?id=c+1');

      await repo.setConversationAccount(_addr, 'c1', ' sb-1 ');
      expect(rest.calls.last.method, 'PUT');
      expect(rest.calls.last.path, '/api/conversation/cli-account');
      expect(rest.calls.last.body, {
        'conversationId': 'c1',
        'provider': 'claude-cli',
        'accountId': 'sb-1',
      });

      rest.reply = {'ok': true, 'conversationId': 'c1', 'accountId': null};
      final cleared = await repo.setConversationAccount(_addr, 'c1', '');
      expect(cleared.data!.isMain, isTrue);
      expect(rest.calls.last.body!['accountId'], isNull);

      rest
        ..status = 409
        ..reply = {'ok': false, 'error': 'Conversation đang có lượt chạy'};
      final busy = await repo.setConversationAccount(_addr, 'c1', 'sb-2');
      expect(busy.ok, isFalse);
      expect(busy.error, contains('lượt chạy'));
    });

    test('Codex gắn conversation gửi provider=codex', () async {
      final rest = _FakeRest(200, {'ok': true, 'conversationId': 'c1'});
      final repo = CliSandboxRepositoryImpl(
        CliSandboxProvider.codex,
        request: rest.call,
      );
      await repo.setConversationAccount(_addr, 'c1', 'sb-7');
      expect(rest.calls.single.body!['provider'], 'codex');
    });
  });

  group('Quota theo accountId', () {
    test('quotaProviderPath: Main không query, sandbox có accountId', () {
      expect(quotaProviderPath('claude'), '/api/quota/claude');
      expect(quotaProviderPath('claude', accountId: ''), '/api/quota/claude');
      expect(quotaProviderPath('codex', accountId: 'main'), '/api/quota/codex');
      expect(
        quotaProviderPath('codex', accountId: 'sb-0123'),
        '/api/quota/codex?accountId=sb-0123',
      );
      expect(
        quotaProviderPath('claude', accountId: 'a b&c'),
        '/api/quota/claude?accountId=a+b%26c',
      );
    });

    test(
      'QuotaRepositoryImpl gọi đúng đường dẫn cho Main và sandbox',
      () async {
        final paths = <String>[];
        final repo = QuotaRepositoryImpl(
          getJson:
              (address, path, {timeout = const Duration(seconds: 6)}) async {
                paths.add(path);
                return {'provider': 'claude', 'groups': <dynamic>[]};
              },
        );
        await repo.fetchProvider(_addr, 'claude');
        final r = await repo.fetchProviderForAccount(_addr, 'codex', 'sb-1');
        expect(r, isNotNull);
        expect(paths, ['/api/quota/claude', '/api/quota/codex?accountId=sb-1']);
      },
    );

    test('fetchProviderForAccount trả null khi server lỗi', () async {
      final repo = QuotaRepositoryImpl(
        getJson: (a, p, {timeout = const Duration(seconds: 6)}) async => null,
      );
      expect(
        await repo.fetchProviderForAccount(_addr, 'claude', 'sb-1'),
        isNull,
      );
    });
  });

  group('SessionSummary.cliAccountId và ServerMeta', () {
    Map<String, dynamic> base() => {
      'id': 'c1',
      'title': 'T',
      'createdAt': '2026-01-01T00:00:00Z',
      'updatedAt': '2026-01-01T00:00:00Z',
      'status': 'idle',
      'currentPhase': 'idle',
    };

    test('JSON cũ không có cliAccountId → rỗng', () {
      expect(SessionSummary.fromJson(base()).cliAccountId, '');
    });

    test('JSON mới có cliAccountId, copyWith giữ/đổi giá trị', () {
      final s = SessionSummary.fromJson({...base(), 'cliAccountId': ' sb-1 '});
      expect(s.cliAccountId, 'sb-1');
      expect(s.copyWith(title: 'U').cliAccountId, 'sb-1');
      expect(s.copyWith(cliAccountId: '').cliAccountId, '');
    });

    test('ServerMeta đọc claudeSandboxModels / codexSandboxModels', () {
      final meta = ServerMeta.fromJson({
        'agySandboxModels': [
          {
            'accountId': 'sb-a',
            'label': 'A',
            'modelIds': ['agy:x'],
          },
        ],
        'claudeSandboxModels': [
          {
            'accountId': 'sb-c',
            'label': 'C',
            'modelIds': ['claude-cli:opus'],
            'modelLabels': {'claude-cli:opus': 'Opus'},
          },
        ],
        'codexSandboxModels': [
          {
            'accountId': 'sb-x',
            'label': 'X',
            'modelIds': ['codex:gpt-high'],
          },
          'rác',
        ],
      });
      expect(meta.agySandboxModels.single.accountId, 'sb-a');
      expect(meta.claudeSandboxModels.single.modelIds, ['claude-cli:opus']);
      expect(meta.codexSandboxModels.single.label, 'X');
    });

    test('ServerMeta cũ không có trường sandbox → danh sách rỗng', () {
      final meta = ServerMeta.fromJson({'hostname': 'h'});
      expect(meta.claudeSandboxModels, isEmpty);
      expect(meta.codexSandboxModels, isEmpty);
    });
  });
}
