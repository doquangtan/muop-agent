use std::cmp::Ordering;
use std::collections::BTreeMap;

use base64::{engine::general_purpose::STANDARD, Engine};
use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};

use crate::infra::app_version::{compare_versions, parse_version};
use crate::infra::isolation;

pub const MANIFEST_SCHEMA: u32 = 1;

const EMBEDDED_PUBKEY_B64: &str = include_str!("pubkey.txt");
const PUBKEY_OVERRIDE_ENV: &str = "MUOP_UPDATE_PUBKEY";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    pub schema: u32,
    pub version: String,
    #[serde(default)]
    pub published_at: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub mandatory: bool,
    #[serde(default)]
    pub min_supported_version: Option<String>,
    #[serde(default)]
    pub assets: BTreeMap<String, Asset>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Asset {
    pub file: String,
    pub size: u64,
    pub sha256: String,
}

/// Giải mã khóa công khai Ed25519 từ chuỗi base64 (không PEM, đúng 32 byte).
pub fn parse_pubkey_b64(raw: &str) -> Result<VerifyingKey, String> {
    let bytes = STANDARD
        .decode(raw.trim())
        .map_err(|e| format!("Khóa công khai không phải base64 hợp lệ: {e}"))?;
    let arr: [u8; 32] = bytes
        .try_into()
        .map_err(|_| "Khóa công khai Ed25519 phải dài đúng 32 byte.".to_string())?;
    VerifyingKey::from_bytes(&arr).map_err(|e| format!("Khóa công khai Ed25519 không hợp lệ: {e}"))
}

/// Trả về khóa công khai Ed25519 được nhúng sẵn trong binary (`pubkey.txt`).
pub fn embedded_pubkey() -> Result<VerifyingKey, String> {
    parse_pubkey_b64(EMBEDDED_PUBKEY_B64)
}

/// Trả về khóa công khai dùng để xác minh manifest.
///
/// Chỉ cho phép ghi đè bằng `MUOP_UPDATE_PUBKEY` khi `MUOP_ISOLATED=1`.
/// Trong mọi chế độ khác luôn dùng khóa công khai nhúng sẵn.
pub fn active_pubkey() -> Result<VerifyingKey, String> {
    let override_b64 = std::env::var(PUBKEY_OVERRIDE_ENV).ok();
    resolve_pubkey(
        isolation::is_isolated(),
        override_b64.as_deref(),
        EMBEDDED_PUBKEY_B64,
    )
}

fn resolve_pubkey(
    isolated: bool,
    override_b64: Option<&str>,
    embedded_b64: &str,
) -> Result<VerifyingKey, String> {
    if isolated {
        if let Some(raw) = override_b64.map(str::trim).filter(|s| !s.is_empty()) {
            return parse_pubkey_b64(raw);
        }
    }
    parse_pubkey_b64(embedded_b64)
}

/// Xác minh chữ ký Ed25519 (base64, không PEM) trên đúng các byte `json_bytes`,
/// sau đó phân tích và kiểm tra tính hợp lệ của manifest.
pub fn parse_and_verify(
    json_bytes: &[u8],
    sig_b64: &str,
    pubkey: &VerifyingKey,
) -> Result<Manifest, String> {
    let sig_raw = STANDARD
        .decode(sig_b64.trim())
        .map_err(|e| format!("Chữ ký manifest không phải base64 hợp lệ: {e}"))?;
    let sig_arr: [u8; 64] = sig_raw
        .try_into()
        .map_err(|_| "Chữ ký Ed25519 phải dài đúng 64 byte.".to_string())?;
    let signature = Signature::from_bytes(&sig_arr);
    pubkey
        .verify_strict(json_bytes, &signature)
        .map_err(|_| "Chữ ký manifest không hợp lệ.".to_string())?;
    parse_and_validate(json_bytes)
}

/// Phân tích JSON manifest và kiểm tra các ràng buộc schema/asset.
pub fn parse_and_validate(json_bytes: &[u8]) -> Result<Manifest, String> {
    let manifest: Manifest = serde_json::from_slice(json_bytes)
        .map_err(|e| format!("Không thể phân tích JSON manifest: {e}"))?;
    validate_manifest(&manifest)?;
    Ok(manifest)
}

fn validate_manifest(manifest: &Manifest) -> Result<(), String> {
    if manifest.schema != MANIFEST_SCHEMA {
        return Err(format!(
            "Phiên bản schema manifest không được hỗ trợ: {} (chỉ chấp nhận {}).",
            manifest.schema, MANIFEST_SCHEMA
        ));
    }
    if parse_version(&manifest.version).is_none() {
        return Err(format!(
            "Phiên bản trong manifest không hợp lệ: '{}'.",
            manifest.version
        ));
    }
    if let Some(ref min_ver) = manifest.min_supported_version {
        if parse_version(min_ver).is_none() {
            return Err(format!(
                "minSupportedVersion trong manifest không hợp lệ: '{min_ver}'."
            ));
        }
    }
    for (key, asset) in &manifest.assets {
        validate_asset(key, asset)?;
    }
    Ok(())
}

fn validate_asset(key: &str, asset: &Asset) -> Result<(), String> {
    let file = &asset.file;
    if file.is_empty()
        || file.trim().is_empty()
        || file.trim() != file
        || file == "."
        || file.contains('/')
        || file.contains('\\')
        || file.contains("..")
        || file.contains('\0')
    {
        return Err(format!("Tên file của gói '{key}' không hợp lệ: '{file}'."));
    }
    if asset.size == 0 {
        return Err(format!("Kích thước của gói '{key}' phải lớn hơn 0."));
    }
    if asset.sha256.len() != 64 || !asset.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!(
            "Mã băm sha256 của gói '{key}' phải gồm đúng 64 ký tự hex."
        ));
    }
    Ok(())
}

/// Ánh xạ cặp `(platform, component)` sang khóa gói trong `manifest.assets`.
pub fn asset_key(platform: &str, component: &str) -> Option<&'static str> {
    let platform = platform.to_ascii_lowercase();
    let component = component.to_ascii_lowercase();
    match (platform.as_str(), component.as_str()) {
        ("linux", "server") => Some("linux-amd64-server"),
        ("linux", "ui") => Some("linux-amd64-ui"),
        ("macos", "pkg" | "app" | "ui" | "server") => Some("macos-arm64-pkg"),
        ("android", "apk" | "app" | "ui") => Some("android-apk"),
        _ => None,
    }
}

/// Trả về `true` chỉ khi `manifest.version > current`.
/// Bằng nhau, hạ cấp hoặc chuỗi phiên bản không hợp lệ đều trả về `false`.
pub fn is_newer(current: &str, manifest: &Manifest) -> bool {
    if parse_version(current).is_none() || parse_version(&manifest.version).is_none() {
        return false;
    }
    compare_versions(&manifest.version, current) == Ordering::Greater
}

/// Trả về `true` nếu bản cập nhật là bắt buộc: cờ `manifest.mandatory` được bật
/// hoặc `minSupportedVersion > current`.
pub fn is_mandatory(current: &str, manifest: &Manifest) -> bool {
    if manifest.mandatory {
        return true;
    }
    if let Some(ref min_ver) = manifest.min_supported_version {
        if parse_version(current).is_some() && parse_version(min_ver).is_some() {
            return compare_versions(min_ver, current) == Ordering::Greater;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};
    use std::sync::Mutex;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    fn sample_keypair(seed: u8) -> (SigningKey, VerifyingKey) {
        let sk = SigningKey::from_bytes(&[seed; 32]);
        let vk = sk.verifying_key();
        (sk, vk)
    }

    fn sample_manifest_json() -> Vec<u8> {
        let json = serde_json::json!({
            "schema": 1,
            "version": "1.1.23-23",
            "publishedAt": "2026-12-25T10:00:00Z",
            "notes": "## Có gì mới\n- Cập nhật OTA",
            "mandatory": false,
            "minSupportedVersion": "1.1.0-1",
            "assets": {
                "linux-amd64-server": {
                    "file": "muop-agent-server_1.1.23-23_amd64.deb",
                    "size": 123456,
                    "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
                },
                "linux-amd64-ui": {
                    "file": "muop-agent_1.1.23-23_amd64.deb",
                    "size": 654321,
                    "sha256": "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789"
                },
                "macos-arm64-pkg": {
                    "file": "muop-agent-macos-1.1.23-23.pkg",
                    "size": 999999,
                    "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                }
            }
        });
        serde_json::to_vec(&json).unwrap()
    }

    fn sign_b64(sk: &SigningKey, data: &[u8]) -> String {
        STANDARD.encode(sk.sign(data).to_bytes())
    }

    #[test]
    fn verify_valid_signature_succeeds() {
        let (sk, vk) = sample_keypair(7);
        let bytes = sample_manifest_json();
        let sig = sign_b64(&sk, &bytes);
        let manifest = parse_and_verify(&bytes, &sig, &vk).expect("chữ ký hợp lệ phải pass");
        assert_eq!(manifest.schema, 1);
        assert_eq!(manifest.version, "1.1.23-23");
        assert_eq!(manifest.assets.len(), 3);
        assert!(!manifest.mandatory);
        assert_eq!(manifest.min_supported_version.as_deref(), Some("1.1.0-1"));
    }

    #[test]
    fn verify_wrong_key_fails() {
        let (sk, _) = sample_keypair(7);
        let (_, other_vk) = sample_keypair(9);
        let bytes = sample_manifest_json();
        let sig = sign_b64(&sk, &bytes);
        let err = parse_and_verify(&bytes, &sig, &other_vk).unwrap_err();
        assert!(err.contains("không hợp lệ"), "{err}");
    }

    #[test]
    fn verify_tampered_single_byte_fails() {
        let (sk, vk) = sample_keypair(7);
        let bytes = sample_manifest_json();
        let sig = sign_b64(&sk, &bytes);
        let mut tampered = bytes.clone();
        let pos = tampered
            .windows(2)
            .position(|w| w == b"23")
            .expect("tìm thấy version");
        tampered[pos + 1] = b'4';
        let err = parse_and_verify(&tampered, &sig, &vk).unwrap_err();
        assert!(err.contains("không hợp lệ"), "{err}");
    }

    #[test]
    fn verify_garbage_base64_and_wrong_length_fail() {
        let (_, vk) = sample_keypair(7);
        let bytes = sample_manifest_json();
        for bad in ["", "!!!not-base64!!!", "AAAA", &STANDARD.encode([1u8; 63])] {
            assert!(
                parse_and_verify(&bytes, bad, &vk).is_err(),
                "phải lỗi: {bad}"
            );
        }
    }

    #[test]
    fn reject_unknown_schema() {
        let (sk, vk) = sample_keypair(7);
        for bad_schema in [0u32, 2u32, 99u32] {
            let bytes = serde_json::to_vec(&serde_json::json!({
                "schema": bad_schema,
                "version": "1.1.23-23"
            }))
            .unwrap();
            let sig = sign_b64(&sk, &bytes);
            let err = parse_and_verify(&bytes, &sig, &vk).unwrap_err();
            assert!(err.contains("schema"), "{err}");
        }
    }

    #[test]
    fn reject_unsafe_asset_file_names() {
        let (sk, vk) = sample_keypair(7);
        for bad_file in [
            "",
            "   ",
            ".",
            "..",
            "../evil.deb",
            "dir/file.deb",
            "dir\\file.deb",
            "foo..bar.deb",
            " file.deb",
            "file.deb ",
        ] {
            let bytes = serde_json::to_vec(&serde_json::json!({
                "schema": 1,
                "version": "1.1.23-23",
                "assets": {
                    "linux-amd64-server": {
                        "file": bad_file,
                        "size": 100,
                        "sha256": "0".repeat(64)
                    }
                }
            }))
            .unwrap();
            let sig = sign_b64(&sk, &bytes);
            let err = parse_and_verify(&bytes, &sig, &vk).unwrap_err();
            assert!(err.contains("Tên file"), "file={bad_file:?}, err={err}");
        }
    }

    #[test]
    fn reject_invalid_sha256_and_zero_size() {
        let (sk, vk) = sample_keypair(7);
        for bad_sha in ["", "abc", &"0".repeat(63), &"0".repeat(65), &"g".repeat(64)] {
            let bytes = serde_json::to_vec(&serde_json::json!({
                "schema": 1,
                "version": "1.1.23-23",
                "assets": {
                    "linux-amd64-server": {
                        "file": "pkg.deb",
                        "size": 100,
                        "sha256": bad_sha
                    }
                }
            }))
            .unwrap();
            let sig = sign_b64(&sk, &bytes);
            let err = parse_and_verify(&bytes, &sig, &vk).unwrap_err();
            assert!(err.contains("sha256"), "sha={bad_sha:?}, err={err}");
        }

        let bytes = serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "version": "1.1.23-23",
            "assets": {
                "linux-amd64-server": {
                    "file": "pkg.deb",
                    "size": 0,
                    "sha256": "0".repeat(64)
                }
            }
        }))
        .unwrap();
        let sig = sign_b64(&sk, &bytes);
        let err = parse_and_verify(&bytes, &sig, &vk).unwrap_err();
        assert!(err.contains("Kích thước"), "{err}");
    }

    #[test]
    fn compare_versions_and_mandatory_rules() {
        let manifest = parse_and_validate(&sample_manifest_json()).unwrap();
        assert!(is_newer("1.1.22-22", &manifest));
        assert!(is_newer("1.1.22+22", &manifest));
        assert!(!is_newer("1.1.23-23", &manifest));
        assert!(!is_newer("1.1.23+23", &manifest));
        assert!(!is_newer("1.1.24-1", &manifest));
        assert!(!is_newer("2.0.0-1", &manifest));
        assert!(!is_newer("khong-hop-le", &manifest));

        // minSupportedVersion = 1.1.0-1
        assert!(is_mandatory("1.0.9-9", &manifest));
        assert!(!is_mandatory("1.1.0-1", &manifest));
        assert!(!is_mandatory("1.1.22-22", &manifest));

        let mut forced = manifest.clone();
        forced.mandatory = true;
        assert!(is_mandatory("1.1.22-22", &forced));
    }

    #[test]
    fn asset_key_mappings() {
        assert_eq!(asset_key("linux", "server"), Some("linux-amd64-server"));
        assert_eq!(asset_key("linux", "ui"), Some("linux-amd64-ui"));
        assert_eq!(asset_key("macos", "pkg"), Some("macos-arm64-pkg"));
        assert_eq!(asset_key("macos", "app"), Some("macos-arm64-pkg"));
        assert_eq!(asset_key("android", "apk"), Some("android-apk"));
        assert_eq!(asset_key("windows", "exe"), None);
    }

    #[test]
    fn pubkey_override_ignored_when_not_isolated() {
        let (_, embedded_vk) = sample_keypair(1);
        let (_, override_vk) = sample_keypair(2);
        let embedded_b64 = STANDARD.encode(embedded_vk.to_bytes());
        let override_b64 = STANDARD.encode(override_vk.to_bytes());

        assert_eq!(
            resolve_pubkey(false, Some(&override_b64), &embedded_b64).unwrap(),
            embedded_vk
        );
        assert_eq!(
            resolve_pubkey(true, Some(&override_b64), &embedded_b64).unwrap(),
            override_vk
        );
        assert_eq!(
            resolve_pubkey(true, None, &embedded_b64).unwrap(),
            embedded_vk
        );
        assert_eq!(
            resolve_pubkey(true, Some("   "), &embedded_b64).unwrap(),
            embedded_vk
        );
    }

    #[test]
    fn active_pubkey_ignores_env_unless_isolated_flag_is_one() {
        let _guard = ENV_LOCK.lock().unwrap();
        let prev_iso = std::env::var_os("MUOP_ISOLATED");
        let prev_pub = std::env::var_os(PUBKEY_OVERRIDE_ENV);

        let embedded = embedded_pubkey().expect("pubkey.txt nhúng phải hợp lệ");
        let (_, override_vk) = sample_keypair(42);
        let override_b64 = STANDARD.encode(override_vk.to_bytes());

        std::env::set_var(PUBKEY_OVERRIDE_ENV, &override_b64);
        std::env::remove_var("MUOP_ISOLATED");
        assert_eq!(active_pubkey().unwrap(), embedded);

        std::env::set_var("MUOP_ISOLATED", "0");
        assert_eq!(active_pubkey().unwrap(), embedded);

        std::env::set_var("MUOP_ISOLATED", "1");
        assert_eq!(active_pubkey().unwrap(), override_vk);

        match prev_iso {
            Some(v) => std::env::set_var("MUOP_ISOLATED", v),
            None => std::env::remove_var("MUOP_ISOLATED"),
        }
        match prev_pub {
            Some(v) => std::env::set_var(PUBKEY_OVERRIDE_ENV, v),
            None => std::env::remove_var(PUBKEY_OVERRIDE_ENV),
        }
    }
}
