import 'package:muop_agent/features/chat/domain/model_groups.dart';

/// Id model của điều phối có thể mang tài khoản agy sandbox ở cuối: `agy:<model>@<accountId>`.
/// Tài khoản chính không có hậu tố. Khớp quy ước của server (`chat::provider::split_account`).
const String kAccountModelSep = '@';

/// Tách tài khoản khỏi id model: `agy:x@sb-1` → (`agy:x`, `sb-1`). Model không phải agy hoặc không có hậu tố
/// (hay hậu tố `main`) trả nguyên id và `account == null`.
({String base, String? account}) splitAccountModel(String id) {
  final raw = id.trim();
  if (!raw.startsWith('agy:')) return (base: raw, account: null);
  final at = raw.lastIndexOf(kAccountModelSep);
  if (at < 0) return (base: raw, account: null);
  final account = raw.substring(at + 1).trim();
  final base = raw.substring(0, at);
  if (account.isEmpty || account == 'main') return (base: base, account: null);
  return (base: base, account: account);
}

/// Ghép tài khoản vào id model agy (rỗng/null/`main` hoặc model khác agy: giữ nguyên, bỏ hậu tố cũ).
String qualifyAccountModel(String model, String? account) {
  final base = splitAccountModel(model).base;
  final acc = (account ?? '').trim();
  if (acc.isEmpty || acc == 'main' || !base.startsWith('agy:')) return base;
  return '$base$kAccountModelSep$acc';
}

/// Tách tài khoản sandbox khỏi id model của cả ba provider (`agy:`, `claude-cli:`, `codex:`):
/// `claude-cli:claude-sonnet-5-5-high@sb-1` → (`claude-cli:claude-sonnet-5-5-high`, `sb-1`).
/// Khớp `split_account` của server; hậu tố rỗng/`main`/không hợp lệ → `account == null`.
({String base, String? account}) splitSandboxModel(String id) {
  final s = splitModelAccount(id);
  return (base: s.base, account: s.accountId);
}

/// Ghép tài khoản sandbox vào id model của cả ba provider. Model không có tiền tố provider hoặc
/// tài khoản rỗng/`main` thì trả id gốc (đã bỏ hậu tố cũ).
String qualifySandboxModel(String model, String? account) =>
    qualifyModelAccount(model, account);

/// Nhãn hiển thị của một tài khoản sandbox trong bảng điều phối (ví dụ `Dev`).
String accountDisplayLabel(String account, Map<String, String> accountLabels) {
  final label = (accountLabels[account] ?? '').trim();
  return label.isEmpty ? 'Sandbox' : label;
}

/// Gom model thành nhóm như `groupModels`, nhưng model của tài khoản sandbox (agy, Claude, Codex) được gom riêng
/// theo tài khoản: id nhóm `<tài khoản>|<nhóm>`, nhãn `<tên model> · <tài khoản>`, id lựa chọn giữ hậu tố tài khoản.
/// Nhóm của tài khoản chính đứng trước. Trong picker, mỗi CLI chỉ truyền model có tiền tố của CLI đó
/// nên nhóm sandbox nằm trong đúng khối provider.
List<ModelGroup> groupModelsWithAccounts(
  Iterable<String> models,
  Map<String, String> labels, {
  required List<String> effortLevels,
  Map<String, String> accountLabels = const {},
}) {
  final main = <String>[];
  final byAccount = <String, List<String>>{};
  for (final id in models) {
    final s = splitSandboxModel(id);
    if (s.account == null) {
      main.add(s.base);
    } else {
      byAccount.putIfAbsent(s.account!, () => []).add(s.base);
    }
  }
  final out = <ModelGroup>[
    ...groupModels(main, labels, effortLevels: effortLevels),
  ];
  final accounts = byAccount.keys.toList()..sort();
  for (final acc in accounts) {
    final tag = accountDisplayLabel(acc, accountLabels);
    for (final g in groupModels(
      byAccount[acc]!,
      labels,
      effortLevels: effortLevels,
    )) {
      out.add(
        ModelGroup(
          id: '$acc|${g.id}',
          label: '${g.label} · $tag',
          options: [
            for (final o in g.options)
              ModelOption(
                id: qualifySandboxModel(o.id, acc),
                groupId: '$acc|${o.groupId}',
                effort: o.effort,
                label: o.label,
              ),
          ],
        ),
      );
    }
  }
  return out;
}
