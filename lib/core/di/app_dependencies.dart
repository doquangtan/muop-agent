import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/api_docs/data/openapi_repository.dart';
import 'package:muop_agent/features/explore/data/explore_repository_impl.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/accounts_common/data/cli_sandbox_repository.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/agy_auth/data/agy_auth_repository_impl.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_repository.dart';
import 'package:muop_agent/features/asr/data/asr_repository_impl.dart';
import 'package:muop_agent/features/asr/data/hybrid_asr_repository.dart';
import 'package:muop_agent/features/asr/data/local_asr_repository.dart';
import 'package:muop_agent/features/claude_auth/data/claude_auth_repository_impl.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';
import 'package:muop_agent/features/codex_auth/data/codex_auth_repository_impl.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';
import 'package:muop_agent/features/chat/data/chat_repository_impl.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/settings/data/permission_mode_repository_impl.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';
import 'package:muop_agent/features/connection/data/connection_repository_impl.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/sftp/data/download_queue.dart';
import 'package:muop_agent/features/sftp/data/local_sftp.dart';
import 'package:muop_agent/features/sftp/data/sftp_repository_impl.dart';
import 'package:muop_agent/features/sftp/data/sftp_transfers.dart';
import 'package:muop_agent/features/sftp/domain/sftp_repository.dart';
import 'package:muop_agent/features/desktop/data/desktop_repository_impl.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';
import 'package:muop_agent/features/docker/data/docker_repository_impl.dart';
import 'package:muop_agent/features/docker/domain/docker_repository.dart';
import 'package:muop_agent/features/processes/data/process_repository_impl.dart';
import 'package:muop_agent/features/processes/domain/process_repository.dart';
import 'package:muop_agent/features/interactions/data/interactions_repository_impl.dart';
import 'package:muop_agent/features/interactions/domain/interactions_repository.dart';
import 'package:muop_agent/features/lsp/data/lsp_repository_impl.dart';
import 'package:muop_agent/features/lsp/domain/lsp_repository.dart';
import 'package:muop_agent/features/telegram/data/telegram_repository_impl.dart';
import 'package:muop_agent/features/telegram/domain/telegram_repository.dart';
import 'package:muop_agent/features/zalobot/data/zalobot_repository_impl.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_repository.dart';
import 'package:muop_agent/features/projects/data/projects_repository_impl.dart';
import 'package:muop_agent/features/trash/data/trash_repository_impl.dart';
import 'package:muop_agent/features/trash/domain/trash_repository.dart';
import 'package:muop_agent/features/quota/data/quota_repository_impl.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';
import 'package:muop_agent/features/projects/domain/projects_repository.dart';
import 'package:muop_agent/features/screen/data/screen_repository_impl.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';
import 'package:muop_agent/features/server_files/data/server_files_repository_impl.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/sessions/data/conversation_sync_controller.dart';
import 'package:muop_agent/features/sessions/data/session_repository_impl.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/setup/data/setup_repository_impl.dart';
import 'package:muop_agent/features/setup/domain/setup_repository.dart';
import 'package:muop_agent/features/ssh/data/ssh_repository_impl.dart';
import 'package:muop_agent/features/ssh/domain/ssh_repository.dart';
import 'package:muop_agent/features/update/data/update_repository_impl.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';

/// Composition root: tạo một lần các kết nối và repository dùng chung cho toàn app.
/// Presentation chỉ lấy các interface ở đây, không biết lớp data cụ thể.
class AppDependencies {
  AppDependencies._();

  static final SocketGateway socket = SocketGateway();

  static final ConnectionRepository connection = ConnectionRepositoryImpl(
    socket,
  );
  static final SessionRepository sessions = SessionRepositoryImpl(socket);
  static final ChatRepository chat = ChatRepositoryImpl(socket);
  static final HybridAsrRepository asr = HybridAsrRepository(
    local: LocalAsrRepository(),
    remote: AsrRepositoryImpl(socket),
  );
  static const PermissionModeRepository permissionMode =
      PermissionModeRepositoryImpl();
  static final InteractionsRepository interactions = InteractionsRepositoryImpl(
    socket,
  );
  static final ProjectsRepository projects = ProjectsRepositoryImpl(socket);
  static final TrashRepository trash = TrashRepositoryImpl();
  static final ExploreRepository explore = ExploreRepositoryImpl(socket);
  static final ServerFilesRepository serverFiles = ServerFilesRepositoryImpl(
    localSftp,
    sftpTransfers,
  );
  static final SshRepository ssh = SshRepositoryImpl(socket);
  static final DockerRepository docker = DockerRepositoryImpl(socket);
  static final ProcessRepository processes = ProcessRepositoryImpl(socket);
  static final SftpRepository sftp = SftpRepositoryImpl();

  /// Phiên "Máy này" và luồng tải xuống dùng chung cho mọi tính năng file (duyệt, chat, cây project)
  static final LocalSftp localSftp = LocalSftp(sftp);
  static final SftpTransfers sftpTransfers = SftpTransfers(sftp);
  static final downloads = DownloadQueue();
  static final LspRepository lsp = LspRepositoryImpl();
  static final ZaloBotRepository zaloBot = ZaloBotRepositoryImpl();
  static final TelegramBotRepository telegramBot = TelegramBotRepositoryImpl();
  static final OpenApiRepository apiDocs = OpenApiRepository();
  static final QuotaAccountRepository quota = QuotaRepositoryImpl(
    gateway: socket,
  );
  static final ScreenRepository screen = ScreenRepositoryImpl(socket);
  static final DesktopRepository desktop = DesktopRepositoryImpl(socket);
  static final AgyAuthRepository agyAuth = AgyAuthRepositoryImpl(socket);
  static final ClaudeSandboxAuthRepository claudeAuth =
      ClaudeAuthRepositoryImpl(socket);
  static final CodexSandboxAuthRepository codexAuth = CodexAuthRepositoryImpl(
    socket,
  );

  /// Tài khoản sandbox bwrap của Claude Code và Codex (REST, một repository mỗi provider).
  static final CliSandboxRepository claudeSandbox = CliSandboxRepositoryImpl(
    CliSandboxProvider.claude,
  );
  static final CliSandboxRepository codexSandbox = CliSandboxRepositoryImpl(
    CliSandboxProvider.codex,
  );
  static final SetupRepository setup = SetupRepositoryImpl(socket);
  static final UpdateRepository update = UpdateRepositoryImpl(socket);

  /// Tạo [ConversationSyncController] dùng chung cổng [socket] và [sessions] cho ChatView.
  static ConversationSyncController createConversationSyncController(
    String serverAddress,
  ) {
    return ConversationSyncController(
      gateway: socket,
      serverAddress: serverAddress,
      sessionRepository: sessions,
    );
  }
}
