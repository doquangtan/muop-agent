import 'dart:async';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/handoff_model.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';

/// Repository bàn giao biết gửi tài khoản sandbox Claude/Codex của conversation ĐÍCH
/// (`accountId` của `POST /api/chat/handoff`). Cần khi đổi về tài khoản chính trong cùng provider
/// (`main`): hậu tố `@id` trên model chỉ diễn đạt được tài khoản sandbox.
abstract interface class CliAccountAwareChatRepository
    implements ChatRepository {
  /// Như [ChatRepository.sendHandoffPrompt], kèm `accountId` của đích (`main` = tài khoản chính,
  /// `sb-...` = tài khoản sandbox).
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
  });
}

/// Kết quả gửi một lượt: phản hồi của máy chủ và, khi lượt đi qua bàn giao, tài khoản của conversation đích.
class ChatDispatchOutcome {
  const ChatDispatchOutcome({
    required this.result,
    this.handedOff = false,
    this.accountId,
  });

  final ChatSendResult result;

  /// Lượt đã đi qua `POST /api/chat/handoff`.
  final bool handedOff;

  /// Tài khoản của conversation đích sau bàn giao (`''` = tài khoản chính); `null` khi không biết.
  final String? accountId;
}

/// Gửi một lượt tới đúng đích theo model và tài khoản, dùng cho agy, Claude Code và Codex:
/// - Chat mới của tài khoản sandbox: agy gửi `agyAccountId`; Claude/Codex gửi model có hậu tố `@<tài khoản>`.
/// - Chat có sẵn: khác provider, hoặc cùng provider nhưng khác tài khoản (Main ↔ sandbox, sandbox ↔ sandbox)
///   thì đi qua bàn giao liên tục; còn lại gửi thẳng (server theo tài khoản đã gắn với conversation).
///
/// [chosenAccountId] là tài khoản người dùng chọn trong menu cho conversation có sẵn (`null` = chưa chọn,
/// `''` = tài khoản chính); [conversationAccountId] là tài khoản đang gắn (`''` = tài khoản chính);
/// [newChatAccountId] chỉ dùng cho chat mới.
Future<ChatDispatchOutcome> dispatchChatPrompt({
  required ChatRepository repo,
  required String address,
  required String prompt,
  required String projectPath,
  required String conversationId,
  required String model,
  required String conversationSource,
  String conversationAccountId = '',
  String? chosenAccountId,
  String newChatAccountId = '',
  String? agentName,
  List<ChatImageAttachment> images = const [],
  String? clientMessageId,
  bool newChatPmMode = false,
}) async {
  final base = splitModelAccount(model).base;
  // PM Mode chỉ gắn vào lượt đầu của chat mới (chưa có conversationId); đường bàn giao không dùng.
  final pmMode = newChatPmMode && conversationId.isEmpty;
  final provider = providerOfModel(base);
  final accountCapable = modelSupportsAccount(base);
  final chosen = (conversationId.isNotEmpty && accountCapable)
      ? chosenAccountId
      : null;
  var handoff = needsHandoff(
    model: base,
    conversationId: conversationId,
    conversationSource: conversationSource,
    conversationAgyAccountId: provider == 'agy' ? conversationAccountId : '',
    targetAgyAccountId: provider == 'agy' ? chosen : null,
  );
  if (!handoff &&
      provider != 'agy' &&
      accountCapable &&
      chosen != null &&
      conversationId.isNotEmpty &&
      conversationSource.isNotEmpty) {
    handoff = chosen.trim() != conversationAccountId.trim();
  }

  if (handoff) {
    // `''` = giữ tài khoản chính / không chỉ định
    final want = (chosen ?? '').trim();
    if (provider == 'agy' && repo is AgyAccountAwareChatRepository) {
      final result = await repo.sendHandoffPromptWithAgyAccount(
        address: address,
        conversationId: conversationId,
        prompt: prompt,
        projectPath: projectPath,
        model: base,
        agyAccountId: want.isEmpty ? 'main' : want,
        agentName: agentName,
        images: images,
        clientMessageId: clientMessageId,
      );
      return ChatDispatchOutcome(
        result: result,
        handedOff: true,
        accountId: want,
      );
    }
    if (accountCapable && provider != 'agy') {
      final qualified = qualifyModelAccount(base, want);
      if (repo is CliAccountAwareChatRepository) {
        final result = await repo.sendHandoffPromptWithCliAccount(
          address: address,
          conversationId: conversationId,
          prompt: prompt,
          projectPath: projectPath,
          model: qualified,
          accountId: want.isEmpty ? 'main' : want,
          agentName: agentName,
          images: images,
          clientMessageId: clientMessageId,
        );
        return ChatDispatchOutcome(
          result: result,
          handedOff: true,
          accountId: want,
        );
      }
      // Không có `accountId` trên đường bàn giao: chỉ diễn đạt được tài khoản sandbox (hậu tố `@id`) hoặc
      // đổi sang provider khác. Đổi về tài khoản chính trong cùng provider mà gửi thế này sẽ vô tình ở lại
      // tài khoản sandbox cũ, nên báo lỗi rõ thay vì gửi sai tài khoản.
      if (want.isEmpty && conversationSource == provider) {
        return ChatDispatchOutcome(
          result: ChatSendResult(
            ok: false,
            conversationId: '',
            projectPath: projectPath,
            clientMessageId: clientMessageId ?? '',
            status: ChatSendStatus.failed,
            error: 'Chưa đổi được về tài khoản chính trong cùng CLI. Hãy mở chat mới hoặc cập nhật ứng dụng.',
          ),
        );
      }
      final result = await repo.sendHandoffPrompt(
        address: address,
        conversationId: conversationId,
        prompt: prompt,
        projectPath: projectPath,
        model: qualified,
        agentName: agentName,
        images: images,
        clientMessageId: clientMessageId,
      );
      return ChatDispatchOutcome(
        result: result,
        handedOff: true,
        accountId: want,
      );
    }
    final result = await repo.sendHandoffPrompt(
      address: address,
      conversationId: conversationId,
      prompt: prompt,
      projectPath: projectPath,
      model: base,
      agentName: agentName,
      images: images,
      clientMessageId: clientMessageId,
    );
    return ChatDispatchOutcome(result: result, handedOff: true);
  }

  final newAccount = newChatAccountId.trim();
  if (newAccount.isNotEmpty && conversationId.isEmpty && accountCapable) {
    if (provider == 'agy') {
      if (repo is AgyAccountAwareChatRepository) {
        return ChatDispatchOutcome(
          result: await repo.sendRemoteChatPromptWithAgyAccount(
            address: address,
            prompt: prompt,
            projectPath: projectPath,
            agyAccountId: newAccount,
            conversationId: conversationId,
            agentName: agentName,
            model: base,
            images: images,
            clientMessageId: clientMessageId,
            pmMode: pmMode,
          ),
        );
      }
    } else {
      return ChatDispatchOutcome(
        result: await repo.sendRemoteChatPrompt(
          address: address,
          prompt: prompt,
          projectPath: projectPath,
          conversationId: conversationId,
          agentName: agentName,
          model: qualifyModelAccount(base, newAccount),
          images: images,
          clientMessageId: clientMessageId,
          pmMode: pmMode,
        ),
      );
    }
  }
  return ChatDispatchOutcome(
    result: await repo.sendRemoteChatPrompt(
      address: address,
      prompt: prompt,
      projectPath: projectPath,
      conversationId: conversationId,
      agentName: agentName,
      model: base,
      images: images,
      clientMessageId: clientMessageId,
      pmMode: pmMode,
    ),
  );
}

/// Repository gửi chat có thể chỉ định tài khoản agy sandbox (`agyAccountId`) cho lượt đầu của
/// conversation agy mới. Tách khỏi [ChatRepository] để không buộc mọi bản cài đặt khác phải đổi chữ ký.
abstract interface class AgyAccountAwareChatRepository
    implements ChatRepository {
  /// Như [ChatRepository.sendRemoteChatPrompt], kèm `agyAccountId` (rỗng/null = tài khoản chính,
  /// không gửi trường). Chỉ gắn trường khi [model] là `agy:*`.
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
  });

  /// Như [ChatRepository.sendHandoffPrompt], kèm `agyAccountId` của đích khi model là agy
  /// (`main` = tài khoản chính, `sb-...` = tài khoản sandbox). Dùng khi đổi tài khoản agy
  /// trong hội thoại đang có: dữ liệu hội thoại nằm riêng theo tài khoản nên phải bàn giao.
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
  });
}

/// Interface (domain) của feature chat. Presentation chỉ phụ thuộc interface này.
abstract class ChatRepository {
  Stream<ChatTurnStreamState> get chatStream;

  /// [pmMode] = true bật PM Mode cho conversation vừa tạo (chỉ dùng ở lượt đầu của chat mới).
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
  });

  /// Gửi lượt sang provider khác với conversation đang mở (agy ↔ Claude) bằng bàn giao
  /// (`POST /api/chat/handoff`). Thành công thì `conversationId` là conversation đích để chuyển sang.
  Future<ChatSendResult> sendHandoffPrompt({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  });

  /// Tra cứu trạng thái gửi tin theo `clientMessageId` qua
  /// `GET /api/chat/message-status?clientMessageId=...`.
  ///
  /// Trả về cùng kiểu [ChatSendResult] với `POST /api/chat/send`: `accepted`, `pending`,
  /// `failed` hoặc `unknown`. Lỗi mạng/timeout luôn trả `unknown` để tránh gửi lặp.
  Future<ChatSendResult> fetchMessageStatus({
    required String address,
    required String clientMessageId,
    Duration timeout = const Duration(seconds: 10),
  });

  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  });

  /// Trả lời yêu cầu quyền dùng tool. Trả về `null` khi máy chủ nhận, hoặc thông báo lỗi.
  Future<String?> answerRemotePermission({
    required String address,
    required String conversationId,
    required String requestId,
    required bool allow,
  });

  /// Quyết định kế hoạch đang chờ duyệt (`ExitPlanMode`) qua `POST /api/chat/plan/answer`.
  /// `decision` là `approve`, `feedback` (kèm góp ý) hoặc `cancel`. Trả về `null` khi máy chủ nhận,
  /// hoặc thông báo lỗi.
  Future<String?> answerRemotePlan({
    required String address,
    required String conversationId,
    required String requestId,
    required String decision,
    String feedback = '',
  });
}
