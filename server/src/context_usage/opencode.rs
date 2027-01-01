//! Phân rã cửa sổ ngữ cảnh cho OpenCode v2.7.0 (`opencode`).
//!
//! - **Ưu tiên 1 (số liệu thật từ OpenCode serve)**: gọi
//!   `GET /api/experimental/session/{id}/context/usage?topItems=50`, lấy:
//!   - `window.measured`, `window.limit`, `window.compactionTrigger`, `window.reserve`, `window.model`
//!   - `buckets[]` (`baseline`, `agents_local`, `agents_global`, `skills`, `mcp`, `cm_catalog`,
//!     `files`, `shell`, `codemode`, `agents`, `media`, `compaction`, `notices`, `reasoning`, `chat`)
//!   - `prompt.tools[]` (từng định nghĩa tool hệ thống) và `prompt.source` (`live` | `estimated`)
//! - **Dự phòng (ước tính)**: khi `opencode serve` không khả dụng hoặc phiên chưa có dữ liệu API,
//!   chuyển sang `estimate::from_session_with_files(..., "opencode")` (chỉ dùng số đo tổng đã lưu
//!   và file hướng dẫn dự kiến, không bịa thành phần).

use super::estimate::{self, limit_of_ids};
use super::sources::{
    self, SourceBuilder, GROUP_ATTACHMENT, GROUP_FILE, GROUP_INSTRUCTIONS, GROUP_MCP,
    GROUP_MESSAGE, GROUP_SKILL, GROUP_SYSTEM,
};
use super::{
    file_name, ContextBreakdown, ContextCategory, ContextItem, ContextMessages, ContextSection,
    ContextToolUsage,
};
use crate::models::ConversationSession;
use serde_json::Value;
use std::collections::HashMap;

pub(super) fn breakdown(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    if let Ok(raw) = fetch_context_usage(&session.id) {
        if has_usage_data(&raw) {
            return parse_opencode(session, &raw, limits);
        }
    }
    estimate::from_session_with_files(session, limits, "opencode")
}

fn is_valid_session_id(id: &str) -> bool {
    let trimmed = id.trim();
    trimmed.starts_with("ses_")
        && trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
}

fn fetch_context_usage(session_id: &str) -> Result<Value, String> {
    if !is_valid_session_id(session_id) {
        return Err("Mã phiên OpenCode không hợp lệ".into());
    }
    let handle = tokio::runtime::Handle::try_current()
        .map_err(|_| "Không có runtime bất đồng bộ cho OpenCode".to_string())?;
    let path = format!("/api/experimental/session/{session_id}/context/usage?topItems=50");
    handle.block_on(async move {
        let client = crate::opencode::process::shared().await?;
        client.get(&path).await
    })
}

fn unwrap_data(raw: &Value) -> &Value {
    raw.get("data").filter(|v| v.is_object()).unwrap_or(raw)
}

fn has_usage_data(raw: &Value) -> bool {
    let data = unwrap_data(raw);
    let measured = data["window"]["measured"].as_u64().unwrap_or(0);
    let estimated_total = data["estimatedTotal"].as_u64().unwrap_or(0);
    let has_buckets = data["buckets"]
        .as_array()
        .is_some_and(|arr| arr.iter().any(|b| b["tokens"].as_u64().unwrap_or(0) > 0));
    measured > 0 || estimated_total > 0 || has_buckets
}

fn u_field(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn s_field<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn model_id_from_window(window: &Value, session: &ConversationSession) -> String {
    let model = &window["model"];
    let pid = s_field(model, "providerID").trim();
    let mid = s_field(model, "id").trim();
    if !pid.is_empty() && !mid.is_empty() {
        let variant = s_field(model, "variant").trim();
        return if variant.is_empty() {
            format!("opencode:{pid}/{mid}")
        } else {
            format!("opencode:{pid}/{mid}#{variant}")
        };
    }
    if !session.context_model.trim().is_empty() {
        session.context_model.trim().to_string()
    } else {
        session.selected_model.trim().to_string()
    }
}

fn looks_like_path(s: &str) -> bool {
    let t = s.trim();
    !t.is_empty() && (t.starts_with('/') || t.starts_with("~/") || t.contains('/'))
}

fn bucket_label(id: &str) -> &'static str {
    match id {
        "baseline" => "System prompt cơ sở",
        "notices" => "Thông báo hệ thống",
        "agents_local" => "Hướng dẫn project",
        "agents_global" => "Hướng dẫn toàn cục",
        "skills" => "Skills",
        "mcp" => "MCP",
        "cm_catalog" => "Định nghĩa công cụ & codemode",
        "files" => "Tệp đã đọc",
        "shell" => "Lệnh shell",
        "codemode" => "Thực thi codemode",
        "agents" => "Sub-agent",
        "media" => "Media / tệp đính kèm",
        "compaction" => "Tóm tắt nén ngữ cảnh",
        "reasoning" => "Suy nghĩ của AI",
        "chat" => "Tin nhắn hội thoại",
        _ => "Khác",
    }
}

/// Chuyển phản hồi `GET /api/experimental/session/{id}/context/usage` của OpenCode sang `ContextBreakdown`.
pub(crate) fn parse_opencode(
    session: &ConversationSession,
    raw: &Value,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    let data = unwrap_data(raw);
    let window = &data["window"];
    let measured = u_field(window, "measured");
    let estimated_total = u_field(data, "estimatedTotal");
    let total = if measured > 0 {
        measured
    } else if estimated_total > 0 {
        estimated_total
    } else {
        session.context_tokens
    };
    let model = model_id_from_window(window, session);
    let api_limit = u_field(window, "limit");
    let max = if api_limit > 0 {
        api_limit
    } else {
        limit_of_ids(&model, &session.selected_model, limits)
    };
    let reserve = u_field(window, "reserve");
    let auto_compact_threshold = window
        .get("compactionTrigger")
        .and_then(Value::as_u64)
        .filter(|&v| v > 0);
    let prompt_source = s_field(&data["prompt"], "source");
    let prompt_is_live = prompt_source == "live";
    let compaction_count = u_field(data, "compactionCount");

    let buckets = data
        .get("buckets")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    // Tổng hợp token theo nhóm danh mục thật từ buckets (không bịa thành phần).
    let mut cat_system = 0u64;
    let mut cat_instructions = 0u64;
    let mut cat_skills = 0u64;
    let mut cat_mcp = 0u64;
    let mut cat_tools = 0u64;
    let mut cat_files = 0u64;
    let mut cat_messages = 0u64;

    let mut instr_items: Vec<ContextItem> = Vec::new();
    let mut skill_items: Vec<ContextItem> = Vec::new();
    let mut mcp_items: Vec<ContextItem> = Vec::new();
    let mut tool_def_items: Vec<ContextItem> = Vec::new();
    let mut file_items: Vec<ContextItem> = Vec::new();
    let mut system_items: Vec<ContextItem> = Vec::new();

    let mut msg_user = 0u64;
    let mut msg_assistant = 0u64;
    let mut msg_thinking = 0u64;
    let mut msg_tool_call = 0u64;
    let mut msg_tool_result = 0u64;
    let mut msg_attachment = 0u64;
    let mut msg_other = 0u64;
    let mut per_tool: HashMap<String, (u64, u64)> = HashMap::new();

    let pct_base = if total > 0 { total } else { estimated_total };
    let mut bld = SourceBuilder::new(pct_base);
    let bucket_estimated = !prompt_is_live || (measured > 0 && estimated_total != measured);

    // Đọc danh sách tool definition thật từ prompt.tools[] (nếu có) để tách chi tiết nhóm công cụ.
    let prompt_tools = data["prompt"]["tools"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    for tool in prompt_tools {
        let tokens = u_field(tool, "tokens");
        if tokens == 0 {
            continue;
        }
        let label = s_field(tool, "label").trim();
        let source = s_field(tool, "source").trim();
        let chars = u_field(tool, "chars");
        let name = if label.is_empty() { source } else { label };
        tool_def_items.push(ContextItem {
            name: name.to_string(),
            detail: source.to_string(),
            tokens,
            deferred: false,
        });
        bld.add(
            format!("tool_def:{name}"),
            GROUP_SYSTEM,
            format!("Công cụ · {name}"),
            String::new(),
            chars,
            tokens,
            bucket_estimated,
            false,
            source,
        );
    }

    for bucket in buckets {
        let id = s_field(bucket, "id");
        let tokens = u_field(bucket, "tokens");
        if tokens == 0 {
            continue;
        }
        let items = bucket
            .get("items")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);

        match id {
            "baseline" | "notices" => {
                cat_system += tokens;
                let mut listed = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    listed += itok;
                    let label = s_field(item, "label").trim();
                    let src = s_field(&item["ref"], "source");
                    let chars = u_field(item, "chars");
                    let name = if label.is_empty() {
                        bucket_label(id)
                    } else {
                        label
                    };
                    system_items.push(ContextItem {
                        name: name.to_string(),
                        detail: src.to_string(),
                        tokens: itok,
                        deferred: false,
                    });
                    bld.add(
                        format!("system:{}:{}", id, s_field(item, "id")),
                        GROUP_SYSTEM,
                        name.to_string(),
                        String::new(),
                        chars,
                        itok,
                        bucket_estimated,
                        false,
                        src,
                    );
                }
                let rem = tokens.saturating_sub(listed);
                if rem > 0 {
                    bld.add(
                        format!("system:{id}:other"),
                        GROUP_SYSTEM,
                        bucket_label(id).to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        "",
                    );
                }
            }
            "agents_local" | "agents_global" => {
                cat_instructions += tokens;
                let scope_note = if id == "agents_global" {
                    "Hướng dẫn toàn cục của OpenCode."
                } else {
                    "Hướng dẫn project do OpenCode nạp."
                };
                let mut listed = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    listed += itok;
                    let ref_name = s_field(&item["ref"], "name").trim();
                    let label_raw = s_field(item, "label").trim();
                    let path = if looks_like_path(ref_name) {
                        ref_name.to_string()
                    } else if looks_like_path(label_raw) {
                        label_raw.to_string()
                    } else {
                        String::new()
                    };
                    let display = if !path.is_empty() {
                        file_name(&path)
                    } else if !label_raw.is_empty() {
                        label_raw.to_string()
                    } else {
                        bucket_label(id).to_string()
                    };
                    let chars = u_field(item, "chars");
                    instr_items.push(ContextItem {
                        name: display.clone(),
                        detail: if !path.is_empty() {
                            path.clone()
                        } else {
                            scope_note.to_string()
                        },
                        tokens: itok,
                        deferred: false,
                    });
                    let src_id = if !path.is_empty() {
                        format!("instruction:{path}")
                    } else {
                        format!("instruction:{}:{}", id, s_field(item, "id"))
                    };
                    bld.add(
                        src_id,
                        GROUP_INSTRUCTIONS,
                        display,
                        path,
                        chars,
                        itok,
                        bucket_estimated,
                        false,
                        scope_note,
                    );
                }
                let rem = tokens.saturating_sub(listed);
                if rem > 0 {
                    bld.add(
                        format!("instruction:{id}:other"),
                        GROUP_INSTRUCTIONS,
                        bucket_label(id).to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        scope_note,
                    );
                }
            }
            "skills" => {
                cat_skills += tokens;
                let mut listed = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    listed += itok;
                    let label = s_field(item, "label").trim();
                    let src = s_field(&item["ref"], "source");
                    let chars = u_field(item, "chars");
                    let name = if label.is_empty() { "skills" } else { label };
                    skill_items.push(ContextItem {
                        name: name.to_string(),
                        detail: src.to_string(),
                        tokens: itok,
                        deferred: false,
                    });
                    bld.add(
                        format!("skill:{}", s_field(item, "id")),
                        GROUP_SKILL,
                        format!("Skill · {name}"),
                        String::new(),
                        chars,
                        itok,
                        bucket_estimated,
                        false,
                        src,
                    );
                }
                let rem = tokens.saturating_sub(listed);
                if rem > 0 {
                    bld.add(
                        "skill:other".to_string(),
                        GROUP_SKILL,
                        "Skills".to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        "",
                    );
                }
            }
            "mcp" => {
                cat_mcp += tokens;
                let mut listed = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    listed += itok;
                    let label = s_field(item, "label").trim();
                    let tool_name = s_field(&item["ref"], "toolName");
                    let chars = u_field(item, "chars");
                    let name = if !label.is_empty() {
                        label
                    } else if !tool_name.is_empty() {
                        tool_name
                    } else {
                        "mcp"
                    };
                    mcp_items.push(ContextItem {
                        name: name.to_string(),
                        detail: tool_name.to_string(),
                        tokens: itok,
                        deferred: false,
                    });
                    bld.add(
                        format!("mcp:{}", s_field(item, "id")),
                        GROUP_MCP,
                        format!("MCP · {name}"),
                        String::new(),
                        chars,
                        itok,
                        bucket_estimated,
                        false,
                        tool_name,
                    );
                }
                let rem = tokens.saturating_sub(listed);
                if rem > 0 {
                    bld.add(
                        "mcp:other".to_string(),
                        GROUP_MCP,
                        "MCP".to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        "",
                    );
                }
            }
            "cm_catalog" => {
                cat_tools += tokens;
                // Nếu prompt.tools[] đã liệt kê từng tool definition thì chỉ bổ sung các mục
                // khác (vd. codemode) hoặc phần chênh lệch từ cm_catalog, tránh tính trùng.
                let mut non_tools_sum = 0u64;
                let mut tools_item_tokens = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    if s_field(&item["ref"], "kind") == "tools" || s_field(item, "id") == "tools" {
                        tools_item_tokens += itok;
                        if prompt_tools.is_empty() {
                            let label = s_field(item, "label").trim();
                            let name = if label.is_empty() {
                                "Tool definitions"
                            } else {
                                label
                            };
                            tool_def_items.push(ContextItem {
                                name: name.to_string(),
                                detail: "tools".to_string(),
                                tokens: itok,
                                deferred: false,
                            });
                            bld.add(
                                "system:tool_definitions".to_string(),
                                GROUP_SYSTEM,
                                name.to_string(),
                                String::new(),
                                u_field(item, "chars"),
                                itok,
                                bucket_estimated,
                                false,
                                "",
                            );
                        }
                    } else {
                        non_tools_sum += itok;
                        let label = s_field(item, "label").trim();
                        let src = s_field(&item["ref"], "source");
                        let name = if label.is_empty() {
                            "cm_catalog"
                        } else {
                            label
                        };
                        tool_def_items.push(ContextItem {
                            name: name.to_string(),
                            detail: src.to_string(),
                            tokens: itok,
                            deferred: false,
                        });
                        bld.add(
                            format!("system:cm:{}", s_field(item, "id")),
                            GROUP_SYSTEM,
                            name.to_string(),
                            String::new(),
                            u_field(item, "chars"),
                            itok,
                            bucket_estimated,
                            false,
                            src,
                        );
                    }
                }
                if prompt_tools.is_empty() && tools_item_tokens == 0 && non_tools_sum < tokens {
                    let rem = tokens.saturating_sub(non_tools_sum);
                    bld.add(
                        "system:cm_catalog".to_string(),
                        GROUP_SYSTEM,
                        bucket_label(id).to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        "",
                    );
                }
            }
            "files" => {
                cat_files += tokens;
                let mut listed = 0u64;
                for item in items {
                    let itok = u_field(item, "tokens");
                    if itok == 0 {
                        continue;
                    }
                    listed += itok;
                    let label_raw = s_field(item, "label").trim();
                    let tool_name = s_field(&item["ref"], "toolName");
                    let path = if looks_like_path(label_raw) {
                        label_raw.to_string()
                    } else {
                        String::new()
                    };
                    let display = if !path.is_empty() {
                        file_name(&path)
                    } else if !label_raw.is_empty() {
                        label_raw.to_string()
                    } else {
                        "Tệp đã đọc".to_string()
                    };
                    let chars = u_field(item, "chars");
                    let in_tok = u_field(item, "inTok");
                    let out_tok = u_field(item, "outTok");
                    let (call_t, res_t) = if in_tok > 0 || out_tok > 0 {
                        (in_tok, out_tok)
                    } else {
                        (0, itok)
                    };
                    msg_tool_call += call_t;
                    msg_tool_result += res_t;
                    let tname = if tool_name.is_empty() {
                        "read"
                    } else {
                        tool_name
                    };
                    let entry = per_tool.entry(tname.to_string()).or_default();
                    entry.0 += call_t;
                    entry.1 += res_t;

                    file_items.push(ContextItem {
                        name: display.clone(),
                        detail: if !path.is_empty() {
                            path.clone()
                        } else {
                            tname.to_string()
                        },
                        tokens: itok,
                        deferred: false,
                    });
                    bld.add(
                        format!("file:{}", s_field(item, "id")),
                        GROUP_FILE,
                        display,
                        path,
                        chars,
                        itok,
                        bucket_estimated,
                        false,
                        if tool_name.is_empty() { "" } else { tool_name },
                    );
                }
                let rem = tokens.saturating_sub(listed);
                if rem > 0 {
                    msg_tool_result += rem;
                    bld.add(
                        "file:other".to_string(),
                        GROUP_FILE,
                        "Tệp đã đọc khác".to_string(),
                        String::new(),
                        0,
                        rem,
                        bucket_estimated,
                        false,
                        "",
                    );
                }
            }
            "reasoning" => {
                cat_messages += tokens;
                msg_thinking += tokens;
                bld.add(
                    "message:thinking".to_string(),
                    GROUP_MESSAGE,
                    "Suy nghĩ của AI".to_string(),
                    String::new(),
                    0,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
            "media" => {
                cat_messages += tokens;
                msg_attachment += tokens;
                let media_bytes = u_field(&data["media"], "bytes");
                bld.add(
                    "attachment:media".to_string(),
                    GROUP_ATTACHMENT,
                    "Media / tệp đính kèm".to_string(),
                    String::new(),
                    media_bytes,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
            "shell" | "codemode" | "agents" => {
                cat_messages += tokens;
                let in_tok = u_field(bucket, "inTok");
                let out_tok = u_field(bucket, "outTok");
                let (call_t, res_t) = if in_tok > 0 || out_tok > 0 {
                    (in_tok, out_tok)
                } else {
                    (0, tokens)
                };
                msg_tool_call += call_t;
                msg_tool_result += res_t;
                let entry = per_tool.entry(id.to_string()).or_default();
                entry.0 += call_t;
                entry.1 += res_t;
                bld.add(
                    format!("message:{id}"),
                    GROUP_MESSAGE,
                    bucket_label(id).to_string(),
                    String::new(),
                    0,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
            "chat" => {
                cat_messages += tokens;
                let in_tok = u_field(bucket, "inTok");
                let out_tok = u_field(bucket, "outTok");
                if in_tok > 0 || out_tok > 0 {
                    msg_user += in_tok;
                    msg_assistant += out_tok;
                    let accounted = in_tok.saturating_add(out_tok);
                    if tokens > accounted {
                        msg_other += tokens - accounted;
                    }
                } else {
                    // OpenCode không tách riêng user/assistant trong bucket `chat`: giữ nguyên ở `other_tokens`.
                    msg_other += tokens;
                }
                bld.add(
                    "message:chat".to_string(),
                    GROUP_MESSAGE,
                    "Tin nhắn hội thoại".to_string(),
                    String::new(),
                    0,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
            "compaction" => {
                cat_messages += tokens;
                msg_other += tokens;
                bld.add(
                    "message:compaction".to_string(),
                    GROUP_MESSAGE,
                    "Tóm tắt nén ngữ cảnh".to_string(),
                    String::new(),
                    0,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
            other => {
                cat_messages += tokens;
                msg_other += tokens;
                bld.add(
                    format!("message:{other}"),
                    GROUP_MESSAGE,
                    other.to_string(),
                    String::new(),
                    0,
                    tokens,
                    bucket_estimated,
                    false,
                    "",
                );
            }
        }
    }

    let mut categories = Vec::new();
    let mut push_cat = |id: &str, name: &str, tokens: u64, kind: &str| {
        if tokens > 0 {
            categories.push(ContextCategory {
                id: id.to_string(),
                name: name.to_string(),
                tokens,
                kind: kind.to_string(),
            });
        }
    };
    push_cat("system_prompt", "System prompt", cat_system, "used");
    push_cat(
        "instructions",
        "Hướng dẫn & quy tắc",
        cat_instructions,
        "used",
    );
    push_cat("skills", "Skills", cat_skills, "used");
    push_cat("mcp_tools", "MCP", cat_mcp, "used");
    push_cat("system_tools", "Công cụ hệ thống", cat_tools, "used");
    push_cat("files", "Tệp đã đọc", cat_files, "used");
    push_cat("messages", "Tin nhắn & hội thoại", cat_messages, "used");
    if max > 0 {
        if reserve > 0 {
            push_cat(
                "autocompact_buffer",
                "Dự phòng nén ngữ cảnh",
                reserve,
                "buffer",
            );
        }
        let free = max.saturating_sub(total).saturating_sub(reserve);
        if free > 0 {
            push_cat("free_space", "Còn trống", free, "free");
        }
    }

    let mut sections = Vec::new();
    let mut push_sec = |id: &str, title: &str, mut items: Vec<ContextItem>| {
        if !items.is_empty() {
            items.sort_by(|a, b| b.tokens.cmp(&a.tokens).then_with(|| a.name.cmp(&b.name)));
            let sum: u64 = items.iter().map(|i| i.tokens).sum();
            sections.push(ContextSection {
                id: id.to_string(),
                title: title.to_string(),
                total_tokens: sum,
                items,
            });
        }
    };
    push_sec("instructions", "Hướng dẫn & quy tắc", instr_items);
    push_sec("skills", "Skills", skill_items);
    push_sec("mcp_tools", "MCP", mcp_items);
    push_sec("system_tools", "Công cụ hệ thống", tool_def_items);
    push_sec("files", "Tệp đã đọc", file_items);
    push_sec("system_prompt", "System prompt", system_items);

    let mut tools: Vec<ContextToolUsage> = per_tool
        .into_iter()
        .map(|(name, (call_tokens, result_tokens))| ContextToolUsage {
            name,
            call_tokens,
            result_tokens,
        })
        .collect();
    tools.sort_by(|a, b| {
        (b.call_tokens + b.result_tokens)
            .cmp(&(a.call_tokens + a.result_tokens))
            .then_with(|| a.name.cmp(&b.name))
    });

    let has_msg_data = msg_user > 0
        || msg_assistant > 0
        || msg_thinking > 0
        || msg_tool_call > 0
        || msg_tool_result > 0
        || msg_attachment > 0
        || msg_other > 0
        || !tools.is_empty();
    let messages = has_msg_data.then_some(ContextMessages {
        user_tokens: msg_user,
        assistant_tokens: msg_assistant,
        thinking_tokens: msg_thinking,
        tool_call_tokens: msg_tool_call,
        tool_result_tokens: msg_tool_result,
        attachment_tokens: msg_attachment,
        other_tokens: msg_other,
        tools,
        attachments: Vec::new(),
    });

    let sources = bld.finish();
    let hints = sources::build_file_hints(&sources, pct_base);
    let mut source_note = if measured > 0 {
        format!(
            "Số liệu từ OpenCode (/context/usage): tổng đo được {measured} token; phân rã theo nhóm từ prompt {}.",
            if prompt_is_live {
                "trực tiếp"
            } else {
                "ước tính"
            }
        )
    } else {
        "Số liệu ước tính từ OpenCode (/context/usage); phiên chưa có lượt đo thực tế từ model."
            .to_string()
    };
    if compaction_count > 0 {
        source_note.push_str(&format!(" Đã nén ngữ cảnh {compaction_count} lần."));
    }

    ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: session.id.clone(),
        provider: "opencode".to_string(),
        model,
        estimated: measured == 0 || !prompt_is_live,
        source_note,
        total_tokens: total,
        max_tokens: max,
        percentage: if max > 0 {
            total as f64 * 100.0 / max as f64
        } else {
            0.0
        },
        auto_compact_threshold,
        categories,
        messages,
        sections,
        sources,
        hints,
        fetched_at: chrono::Utc::now().to_rfc3339(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context_usage::blank_session;
    use serde_json::json;

    fn live_sample() -> Value {
        json!({
            "data": {
                "sessionID": "ses_d32bb0a90ffee3NEsnHzVusLmz",
                "throughSeq": 21,
                "compacted": false,
                "compactionCount": 0,
                "estimatedTotal": 9192,
                "window": {
                    "measured": 8548,
                    "limit": 200000,
                    "compactionTrigger": 170000,
                    "reserve": 30000,
                    "lastOutput": 2,
                    "lastReasoning": 1,
                    "model": {
                        "id": "deepseek-v4.1-flash-free",
                        "providerID": "opencode",
                        "variant": "low"
                    }
                },
                "cache": {
                    "last": { "input": 356, "cacheRead": 8192, "cacheWrite": 0 },
                    "session": { "input": 7492, "cacheRead": 9472, "cacheWrite": 0 },
                    "misses": 0
                },
                "media": { "count": 0, "bytes": 0 },
                "prompt": {
                    "source": "live",
                    "system": [
                        { "label": "Base harness prompt", "source": "core/system", "chars": 1808, "tokens": 452 },
                        { "label": "/tmp/repo/AGENTS.md", "source": "core/instructions", "chars": 106, "tokens": 27 }
                    ],
                    "tools": [
                        { "label": "read", "source": "tool/read", "chars": 889, "tokens": 254 },
                        { "label": "shell", "source": "tool/shell", "chars": 1944, "tokens": 555 }
                    ]
                },
                "buckets": [
                    {
                        "id": "cm_catalog",
                        "tokens": 4700,
                        "count": 2,
                        "items": [
                            { "id": "tools", "label": "Tool definitions (11)", "tokens": 3481, "chars": 12184, "ref": { "kind": "tools" } },
                            { "id": "sys:2:core/codemode", "label": "codemode", "tokens": 1219, "chars": 4266, "ref": { "kind": "instruction", "source": "core/codemode" } }
                        ]
                    },
                    {
                        "id": "skills",
                        "tokens": 3744,
                        "count": 1,
                        "items": [
                            { "id": "sys:3:core/skill-guidance", "label": "skill-guidance", "tokens": 3744, "chars": 14976, "ref": { "kind": "instruction", "source": "core/skill-guidance" } }
                        ]
                    },
                    {
                        "id": "baseline",
                        "tokens": 582,
                        "count": 1,
                        "items": [
                            { "id": "sys:0:core/system", "label": "Base harness prompt", "tokens": 452, "chars": 1808, "ref": { "kind": "system", "source": "core/system" } }
                        ]
                    },
                    {
                        "id": "files",
                        "tokens": 78,
                        "count": 1,
                        "items": [
                            { "id": "msg1:call1", "label": "/tmp/repo/hello.txt", "tokens": 78, "chars": 147, "ref": { "kind": "part", "toolName": "read" } }
                        ]
                    },
                    {
                        "id": "reasoning",
                        "tokens": 54,
                        "count": 1,
                        "items": []
                    },
                    {
                        "id": "agents_local",
                        "tokens": 27,
                        "count": 1,
                        "items": [
                            { "id": "sys:4:core/instructions", "label": "/tmp/repo/AGENTS.md", "tokens": 27, "chars": 106, "ref": { "kind": "instruction", "source": "core/instructions", "name": "/tmp/repo/AGENTS.md" } }
                        ]
                    },
                    {
                        "id": "chat",
                        "tokens": 7,
                        "count": 1,
                        "items": [
                            { "id": "item:1", "label": "Read hello.txt", "tokens": 7, "chars": 28, "ref": { "kind": "message" } }
                        ]
                    }
                ]
            }
        })
    }

    #[test]
    fn parses_live_opencode_context_usage_accurately() {
        let session = blank_session("ses_d32bb0a90ffee3NEsnHzVusLmz", "opencode");
        let b = parse_opencode(&session, &live_sample(), &HashMap::new());
        assert!(b.ok);
        assert!(!b.estimated);
        assert_eq!(b.provider, "opencode");
        assert_eq!(b.model, "opencode:opencode/deepseek-v4.1-flash-free#low");
        assert_eq!(b.total_tokens, 8548);
        assert_eq!(b.max_tokens, 200_000);
        assert_eq!(b.auto_compact_threshold, Some(170_000));
        assert!((b.percentage - 4.274).abs() < 1e-6);

        let cat = |id: &str| b.categories.iter().find(|c| c.id == id);
        assert_eq!(cat("system_prompt").unwrap().tokens, 582);
        assert_eq!(cat("instructions").unwrap().tokens, 27);
        assert_eq!(cat("skills").unwrap().tokens, 3744);
        assert_eq!(cat("system_tools").unwrap().tokens, 4700);
        assert_eq!(cat("files").unwrap().tokens, 78);
        assert_eq!(cat("messages").unwrap().tokens, 61);
        assert_eq!(cat("autocompact_buffer").unwrap().kind, "buffer");
        assert_eq!(cat("autocompact_buffer").unwrap().tokens, 30_000);
        assert_eq!(cat("free_space").unwrap().tokens, 200_000 - 8548 - 30_000);
        // Không bịa bucket MCP khi phiên không có MCP
        assert!(cat("mcp_tools").is_none());

        let instr = b
            .sources
            .iter()
            .find(|s| s.group == GROUP_INSTRUCTIONS)
            .unwrap();
        assert_eq!(instr.label, "AGENTS.md");
        assert_eq!(instr.path, "/tmp/repo/AGENTS.md");
        assert_eq!(instr.tokens, 27);

        let file = b.sources.iter().find(|s| s.group == GROUP_FILE).unwrap();
        assert_eq!(file.label, "hello.txt");
        assert_eq!(file.path, "/tmp/repo/hello.txt");
        assert_eq!(file.tokens, 78);

        let msg = b.messages.as_ref().unwrap();
        assert_eq!(msg.thinking_tokens, 54);
        assert_eq!(msg.tool_result_tokens, 78);
        assert_eq!(msg.other_tokens, 7);
        assert_eq!(msg.user_tokens, 0);
        assert_eq!(msg.assistant_tokens, 0);
        assert_eq!(msg.tools[0].name, "read");
    }

    #[test]
    fn generates_hints_for_large_opencode_instruction_file_and_handles_compaction() {
        let session = blank_session("ses_big", "opencode");
        let raw = json!({
            "data": {
                "compacted": true,
                "compactionCount": 2,
                "estimatedTotal": 10000,
                "window": {
                    "measured": 10000,
                    "limit": 100000,
                    "compactionTrigger": 85000,
                    "reserve": 15000,
                    "model": { "providerID": "muse", "id": "muse-glimmer-1.5" }
                },
                "prompt": { "source": "live", "system": [], "tools": [] },
                "buckets": [
                    {
                        "id": "agents_local",
                        "tokens": 2500,
                        "count": 1,
                        "items": [
                            { "id": "a1", "label": "/proj/AGENTS.md", "tokens": 2500, "chars": 10000, "ref": { "kind": "instruction", "name": "/proj/AGENTS.md" } }
                        ]
                    },
                    {
                        "id": "mcp",
                        "tokens": 500,
                        "count": 1,
                        "items": [
                            { "id": "m1", "label": "muop-agent", "tokens": 500, "chars": 2000, "ref": { "kind": "tools", "toolName": "muop-agent" } }
                        ]
                    }
                ]
            }
        });
        let b = parse_opencode(&session, &raw, &HashMap::new());
        assert_eq!(b.model, "opencode:muse/muse-glimmer-1.5");
        assert!(b.source_note.contains("Đã nén ngữ cảnh 2 lần"));
        assert!(!b.hints.is_empty());
        assert_eq!(b.hints[0].severity, "warn");
        assert!(b.hints[0].title.contains("AGENTS.md"));
        assert!(b.sources.iter().any(|s| s.group == GROUP_MCP));
    }

    #[test]
    fn fallback_estimation_works_when_opencode_serve_unavailable() {
        let mut session = blank_session("ses_offline", "opencode");
        session.context_tokens = 4000;
        session.context_model = "opencode:opencode/deepseek-v4.1-flash-free#low".into();
        let limits =
            HashMap::from([("opencode:opencode/deepseek-v4.1-flash-free".into(), 200_000)]);
        let b = estimate::from_session_with_files(&session, &limits, "opencode");
        assert!(b.ok && b.estimated);
        assert_eq!(b.provider, "opencode");
        assert_eq!(b.total_tokens, 4000);
        assert_eq!(b.max_tokens, 200_000);
        assert!(b.source_note.contains("OpenCode"));
    }

    #[test]
    fn rejects_invalid_opencode_session_ids() {
        assert!(is_valid_session_id("ses_abc123_XYZ-9"));
        assert!(!is_valid_session_id("../etc/passwd"));
        assert!(!is_valid_session_id("not_a_ses_id"));
        assert!(!is_valid_session_id(""));
    }
}
