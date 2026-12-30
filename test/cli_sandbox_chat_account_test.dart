import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';

/// Ghi lại mọi lời gọi gửi để kiểm tra payload (model có hậu tố `@id`, `accountId`, đường bàn giao).
class _Call {
  _Call(this.kind, this.model, {this.accountId, this.conversationId = ''});

  final String kind;
  final String model;
  final String? accountId;
  final String conversationId;

  @override
  String toString() => '$kind($model, account=$accountId, cid=$conversationId)';
}

ChatSendResult _ok(String conversationId) => ChatSendResult(
  ok: true,
  conversationId: conversationId,
  projectPath: '/work/muop-agent',
);

class _BaseRepo implements ChatRepository {
  final calls = <_Call>[];

  @override
  Stream<ChatTurnStreamState> get chatStream => const Stream.empty();

  @override
  Future<ChatSendResult> sendRemoteChatPrompt({
    required String address,
    required String prompt,
    required String projectPath,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    bool pmMode = false,
  }) async {
    calls.add(_Call('send', model ?? '', conversationId: conversationId ?? ''));
    return _ok('new-conv');
  }

  @override
  Future<ChatSendResult> sendHandoffPrompt({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) async {
    calls.add(_Call('handoff', model, conversationId: conversationId));
    return _ok('handoff-conv');
  }

  @override
  Future<ChatSendResult> fetchMessageStatus({
    required String address,
    required String clientMessageId,
    Duration timeout = const Duration(seconds: 10),
  }) => throw UnimplementedError();

  @override
  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  }) => throw UnimplementedError();

  @override
  Future<String?> answerRemotePermission({
    required String address,
    required String conversationId,
    required String requestId,
    required bool allow,
  }) => throw UnimplementedError();

  @override
  Future<String?> answerRemotePlan({
    required String address,
    required String conversationId,
    required String requestId,
    required String decision,
    String feedback = '',
  }) => throw UnimplementedError();
}

/// Bản cài đặt biết `accountId` trên đường bàn giao Claude/Codex và `agyAccountId` của agy.
class _AwareRepo extends _BaseRepo
    implements CliAccountAwareChatRepository, AgyAccountAwareChatRepository {
  @override
  Future<ChatSendResult> sendHandoffPromptWithCliAccount({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    required String accountId,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) async {
    calls.add(
      _Call(
        'handoff-cli',
        model,
        accountId: accountId,
        conversationId: conversationId,
      ),
    );
    return _ok('handoff-conv');
  }

  @override
  Future<ChatSendResult> sendRemoteChatPromptWithAgyAccount({
    required String address,
    required String prompt,
    required String projectPath,
    required String? agyAccountId,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    bool pmMode = false,
  }) async {
    calls.add(
      _Call(
        'send-agy',
        model ?? '',
        accountId: agyAccountId,
        conversationId: conversationId ?? '',
      ),
    );
    return _ok('new-conv');
  }

  @override
  Future<ChatSendResult> sendHandoffPromptWithAgyAccount({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    required String agyAccountId,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) async {
    calls.add(
      _Call(
        'handoff-agy',
        model,
        accountId: agyAccountId,
        conversationId: conversationId,
      ),
    );
    return _ok('handoff-conv');
  }
}

Future<ChatDispatchOutcome> _dispatch(
  ChatRepository repo, {
  required String model,
  String conversationId = '',
  String conversationSource = '',
  String conversationAccountId = '',
  String? chosenAccountId,
  String newChatAccountId = '',
}) => dispatchChatPrompt(
  repo: repo,
  address: 'http://test.local',
  prompt: 'xin chào',
  projectPath: '/work/muop-agent',
  conversationId: conversationId,
  model: model,
  conversationSource: conversationSource,
  conversationAccountId: conversationAccountId,
  chosenAccountId: chosenAccountId,
  newChatAccountId: newChatAccountId,
  clientMessageId: 'm1',
);

void main() {
  group('Chat mới: model gửi lên có hậu tố @tài khoản', () {
    test('Claude sandbox gửi claude-cli:<model>@id', () async {
      final repo = _AwareRepo();
      await _dispatch(
        repo,
        model: 'claude-cli:claude-sonnet-5-5-high',
        newChatAccountId: 'sb-claude1',
      );
      expect(repo.calls.single.kind, 'send');
      expect(
        repo.calls.single.model,
        'claude-cli:claude-sonnet-5-5-high@sb-claude1',
      );
    });

    test('Codex sandbox gửi codex:<model>@id', () async {
      final repo = _AwareRepo();
      await _dispatch(
        repo,
        model: 'codex:gpt-5-medium',
        newChatAccountId: 'sb-codex1',
      );
      expect(repo.calls.single.model, 'codex:gpt-5-medium@sb-codex1');
    });

    test(
      'tài khoản chính không thêm hậu tố, dù repository có hỗ trợ tài khoản',
      () async {
        final repo = _AwareRepo();
        await _dispatch(repo, model: 'claude-cli:claude-sonnet-5-5-high');
        await _dispatch(repo, model: 'codex:gpt-5-medium');
        expect(repo.calls.map((c) => c.model), [
          'claude-cli:claude-sonnet-5-5-high',
          'codex:gpt-5-medium',
        ]);
        expect(repo.calls.every((c) => c.kind == 'send'), isTrue);
      },
    );

    test(
      'agy giữ nguyên hành vi cũ: gửi agyAccountId, model không hậu tố',
      () async {
        final repo = _AwareRepo();
        await _dispatch(
          repo,
          model: 'agy:gemini-4-argon-medium',
          newChatAccountId: 'sb-dev',
        );
        expect(repo.calls.single.kind, 'send-agy');
        expect(repo.calls.single.model, 'agy:gemini-4-argon-medium');
        expect(repo.calls.single.accountId, 'sb-dev');
      },
    );

    test('model đã có hậu tố cũ được thay bằng tài khoản mới', () async {
      final repo = _AwareRepo();
      await _dispatch(
        repo,
        model: 'codex:gpt-5-medium@sb-old',
        newChatAccountId: 'sb-codex1',
      );
      expect(repo.calls.single.model, 'codex:gpt-5-medium@sb-codex1');
    });
  });

  group('Chat có sẵn: đổi tài khoản đi qua bàn giao liên tục', () {
    test(
      'Main → Claude sandbox: bàn giao với accountId và model có hậu tố',
      () async {
        final repo = _AwareRepo();
        final out = await _dispatch(
          repo,
          model: 'claude-cli:claude-sonnet-5-5-high',
          conversationId: 'c1',
          conversationSource: 'claude-cli',
          chosenAccountId: 'sb-claude1',
        );
        expect(repo.calls.single.kind, 'handoff-cli');
        expect(repo.calls.single.accountId, 'sb-claude1');
        expect(
          repo.calls.single.model,
          'claude-cli:claude-sonnet-5-5-high@sb-claude1',
        );
        expect(out.handedOff, isTrue);
        expect(out.accountId, 'sb-claude1');
        expect(out.result.conversationId, 'handoff-conv');
      },
    );

    test('sandbox A → sandbox B (Codex) cũng bàn giao', () async {
      final repo = _AwareRepo();
      await _dispatch(
        repo,
        model: 'codex:gpt-5-medium',
        conversationId: 'c1',
        conversationSource: 'codex',
        conversationAccountId: 'sb-codex1',
        chosenAccountId: 'sb-codex2',
      );
      expect(repo.calls.single.kind, 'handoff-cli');
      expect(repo.calls.single.accountId, 'sb-codex2');
    });

    test(
      'sandbox → tài khoản chính: accountId "main" và model không hậu tố',
      () async {
        final repo = _AwareRepo();
        final out = await _dispatch(
          repo,
          model: 'claude-cli:claude-sonnet-5-5-high@sb-claude1',
          conversationId: 'c1',
          conversationSource: 'claude-cli',
          conversationAccountId: 'sb-claude1',
          chosenAccountId: '',
        );
        expect(repo.calls.single.kind, 'handoff-cli');
        expect(repo.calls.single.accountId, 'main');
        expect(repo.calls.single.model, 'claude-cli:claude-sonnet-5-5-high');
        expect(out.accountId, '');
      },
    );

    test(
      'cùng tài khoản hoặc chưa chọn gì thì gửi thẳng, không bàn giao',
      () async {
        final repo = _AwareRepo();
        await _dispatch(
          repo,
          model: 'claude-cli:claude-sonnet-5-5-high',
          conversationId: 'c1',
          conversationSource: 'claude-cli',
          conversationAccountId: 'sb-claude1',
          chosenAccountId: 'sb-claude1',
        );
        await _dispatch(
          repo,
          model: 'codex:gpt-5-medium',
          conversationId: 'c2',
          conversationSource: 'codex',
          conversationAccountId: 'sb-codex1',
        );
        expect(repo.calls.every((c) => c.kind == 'send'), isTrue);
        expect(repo.calls.map((c) => c.conversationId), ['c1', 'c2']);
      },
    );

    test(
      'khác provider (agy → Claude sandbox) vẫn bàn giao, mang tài khoản đích',
      () async {
        final repo = _AwareRepo();
        await _dispatch(
          repo,
          model: 'claude-cli:claude-sonnet-5-5-high',
          conversationId: 'c1',
          conversationSource: 'agy',
          conversationAccountId: 'sb-dev',
          chosenAccountId: 'sb-claude1',
        );
        expect(repo.calls.single.kind, 'handoff-cli');
        expect(repo.calls.single.accountId, 'sb-claude1');
      },
    );

    test('agy đổi tài khoản giữ nguyên đường bàn giao agyAccountId', () async {
      final repo = _AwareRepo();
      await _dispatch(
        repo,
        model: 'agy:gemini-4-argon-medium',
        conversationId: 'c1',
        conversationSource: 'agy',
        conversationAccountId: '',
        chosenAccountId: 'sb-dev',
      );
      expect(repo.calls.single.kind, 'handoff-agy');
      expect(repo.calls.single.accountId, 'sb-dev');
    });

    test(
      'repository cũ (không có accountId): sandbox đích vẫn đi bằng hậu tố @id',
      () async {
        final repo = _BaseRepo();
        await _dispatch(
          repo,
          model: 'codex:gpt-5-medium',
          conversationId: 'c1',
          conversationSource: 'codex',
          chosenAccountId: 'sb-codex1',
        );
        expect(repo.calls.single.kind, 'handoff');
        expect(repo.calls.single.model, 'codex:gpt-5-medium@sb-codex1');
      },
    );

    test('repository cũ: đổi về tài khoản chính trong cùng CLI báo lỗi rõ, không gửi nhầm tài khoản', () async {
      final repo = _BaseRepo();
      final out = await _dispatch(
        repo,
        model: 'claude-cli:claude-sonnet-5-5-high',
        conversationId: 'c1',
        conversationSource: 'claude-cli',
        conversationAccountId: 'sb-claude1',
        chosenAccountId: '',
      );
      expect(repo.calls, isEmpty);
      expect(out.result.ok, isFalse);
      expect(out.result.error, isNotEmpty);
    });
  });
}
