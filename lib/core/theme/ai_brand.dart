import 'dart:ui' show Color;

/// Ba hãng AI (CLI) của app. Chip tên model, mức suy nghĩ, tài khoản (Main/Sandbox) và biểu tượng của cùng một
/// hãng dùng chung MỘT màu chủ đạo lấy từ file này. Muốn đổi màu hãng thì chỉ sửa [AiBrandPalette].
enum AiBrand {
  /// Claude Code CLI (`claude-cli:`)
  claude,

  /// OpenAI Codex (`codex:`)
  codex,

  /// Google Antigravity (`agy:`)
  antigravity;

  /// Hãng của một id model theo CLI chạy nó: `claude-cli:*` là Claude, `codex:*`/model GPT là Codex,
  /// `agy:*` (kể cả model Claude chạy qua agy) là Antigravity.
  /// `opencode:*` không nằm trong [AiBrand] (dùng token `colorScheme.tertiary` qua `ProviderBrandIcon` /
  /// `OpencodeBrandIcon` ở `ai_brand_icon.dart`) nên trả `null`. `null` khi id rỗng.
  static AiBrand? ofModel(String model) {
    final id = model.trim().toLowerCase();
    if (id.isEmpty) return null;
    if (id.startsWith('opencode:')) return null;
    if (id.startsWith('claude-cli:')) return claude;
    if (id.startsWith('codex:') || id.startsWith('codex-cli:')) return codex;
    if (id.startsWith('agy:') || id.startsWith('antigravity:')) {
      return antigravity;
    }
    if (id.startsWith('claude-')) return claude;
    if (id.startsWith('gpt-') || id.startsWith('o1') || id.startsWith('o3')) {
      return codex;
    }
    if (id.startsWith('gemini-')) return antigravity;
    return null;
  }

  /// Hãng theo khóa provider (`claude`, `claude-cli`, `codex`, `codex-cli`, `agy`, `antigravity`).
  /// `opencode` trả `null` để nơi gọi dùng `ProviderBrandIcon` / `ProviderBrandBadge` (token `colorScheme.tertiary`).
  static AiBrand? ofProviderKey(String key) {
    switch (key.trim().toLowerCase()) {
      case 'opencode':
        return null;
      case 'claude':
      case 'claude-cli':
        return claude;
      case 'codex':
      case 'codex-cli':
        return codex;
      case 'agy':
      case 'antigravity':
        return antigravity;
    }
    return null;
  }

  Color get color => AiBrandPalette.of(this);

  String get label => switch (this) {
    claude => 'Claude',
    codex => 'Codex',
    antigravity => 'Antigravity',
  };
}

/// Màu chủ đạo của từng hãng (một nơi duy nhất).
///
/// Nguồn và mức chắc chắn (tra cứu 2026-12-31):
/// - **Claude `#D97757`** ("Anthropic Clay", màu nhấn cam trong bộ nhận diện/skill brand-guidelines của Anthropic).
///   Có nguồn công khai thống nhất, không có trang brand chính thức nêu mã hex.
/// - **Codex `#10A37F`** (xanh OpenAI/ChatGPT). KHÔNG có mã màu riêng cho Codex: bộ nhận diện OpenAI chính thức
///   là đen/trắng (`#080808`), không dùng được làm màu nhấn trên nền tối, nên lấy xanh OpenAI quen thuộc.
/// - **Antigravity `#4285F4`** (xanh Google). Logo Antigravity là biểu tượng nhiều màu, trang press của Google
///   không công bố mã hex; xanh Google là màu gần nhất đại diện cho hãng.
/// Hai màu sau là lựa chọn gần đúng, đổi tại đây nếu có mã chính thức.
class AiBrandPalette {
  const AiBrandPalette._();

  static const Color claude = Color(0xFFD97757);
  static const Color codex = Color(0xFF10A37F);
  static const Color antigravity = Color(0xFF4285F4);

  static Color of(AiBrand brand) => switch (brand) {
    AiBrand.claude => claude,
    AiBrand.codex => codex,
    AiBrand.antigravity => antigravity,
  };
}
