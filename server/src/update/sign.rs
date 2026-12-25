use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use base64::{engine::general_purpose::STANDARD, Engine};
use ed25519_dalek::{Signer, SigningKey};
use rand::rngs::OsRng;
use zeroize::Zeroizing;

use super::manifest;

pub const PRIVATE_KEY_FILE: &str = "muop-update-ed25519.key";
pub const PUBLIC_KEY_FILE: &str = "muop-update-ed25519.pub";

/// Chạy các lệnh ký/xác minh release trước khi khởi tạo runtime server.
pub fn run_cli(args: &[String]) -> Result<(), String> {
    let Some((cmd, rest)) = args.split_first() else {
        return Err("Thiếu lệnh con release.".to_string());
    };
    match cmd.as_str() {
        "release-keygen" => {
            let flags = parse_flags(rest, &["--out"], "release-keygen --out <dir>")?;
            let out_dir = PathBuf::from(&flags["--out"]);
            let (priv_path, pub_path) = generate_keypair(&out_dir)?;
            println!("Đã tạo khóa riêng: {}", priv_path.display());
            println!("Đã tạo khóa công khai: {}", pub_path.display());
            Ok(())
        }
        "release-sign" => {
            let flags = parse_flags(
                rest,
                &["--key", "--manifest", "--out"],
                "release-sign --key <file> --manifest <latest.json> --out <latest.json.sig>",
            )?;
            sign_manifest_file(
                Path::new(&flags["--key"]),
                Path::new(&flags["--manifest"]),
                Path::new(&flags["--out"]),
            )?;
            println!("Đã ký manifest và ghi chữ ký tới: {}", flags["--out"]);
            Ok(())
        }
        "release-verify" => {
            let flags = parse_flags(
                rest,
                &["--pub", "--manifest", "--sig"],
                "release-verify --pub <file|builtin> --manifest <f> --sig <f>",
            )?;
            let m = verify_manifest_file(
                &flags["--pub"],
                Path::new(&flags["--manifest"]),
                Path::new(&flags["--sig"]),
            )?;
            println!(
                "Chữ ký hợp lệ: version={} (schema={}, assets={})",
                m.version,
                m.schema,
                m.assets.len()
            );
            Ok(())
        }
        other => Err(format!("Lệnh con không được hỗ trợ: {other}")),
    }
}

fn parse_flags(
    args: &[String],
    required: &[&str],
    usage: &str,
) -> Result<HashMap<String, String>, String> {
    let mut map = HashMap::new();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        let (flag, value) = if let Some((k, v)) = arg.split_once('=') {
            (k, v.to_string())
        } else {
            let Some(next) = args.get(i + 1) else {
                return Err(format!(
                    "Thiếu giá trị cho tham số '{arg}'. Cách dùng: muop-agent-server {usage}"
                ));
            };
            i += 1;
            (arg.as_str(), next.clone())
        };
        if !required.contains(&flag) {
            return Err(format!(
                "Tham số không hợp lệ: '{flag}'. Cách dùng: muop-agent-server {usage}"
            ));
        }
        if map.contains_key(flag) {
            return Err(format!("Tham số bị lặp: '{flag}'."));
        }
        if value.is_empty() {
            return Err(format!("Giá trị cho tham số '{flag}' không được rỗng."));
        }
        map.insert(flag.to_string(), value);
        i += 1;
    }
    for &flag in required {
        if !map.contains_key(flag) {
            return Err(format!(
                "Thiếu tham số bắt buộc '{flag}'. Cách dùng: muop-agent-server {usage}"
            ));
        }
    }
    Ok(map)
}

/// Sinh cặp khóa Ed25519 và lưu vào `out_dir`.
/// Khóa riêng được ghi dạng base64 seed với quyền `0600` và không ghi đè file đã có.
pub fn generate_keypair(out_dir: &Path) -> Result<(PathBuf, PathBuf), String> {
    fs::create_dir_all(out_dir)
        .map_err(|e| format!("Không thể tạo thư mục '{}': {e}", out_dir.display()))?;

    let priv_path = out_dir.join(PRIVATE_KEY_FILE);
    let pub_path = out_dir.join(PUBLIC_KEY_FILE);

    let signing_key = SigningKey::generate(&mut OsRng);
    let seed = Zeroizing::new(signing_key.to_bytes());
    let seed_b64 = Zeroizing::new(format!("{}\n", STANDARD.encode(*seed)));
    let pub_b64 = format!(
        "{}\n",
        STANDARD.encode(signing_key.verifying_key().to_bytes())
    );

    write_new_file(&priv_path, seed_b64.as_bytes(), 0o600)?;
    if let Err(e) = write_new_file(&pub_path, pub_b64.as_bytes(), 0o644) {
        let _ = fs::remove_file(&priv_path);
        return Err(e);
    }

    Ok((priv_path, pub_path))
}

fn write_new_file(path: &Path, contents: &[u8], mode: u32) -> Result<(), String> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(mode);
    }
    let mut file = opts
        .open(path)
        .map_err(|e| format!("Không thể tạo file '{}': {e}", path.display()))?;
    file.write_all(contents)
        .map_err(|e| format!("Không thể ghi file '{}': {e}", path.display()))?;
    file.sync_all()
        .map_err(|e| format!("Không thể đồng bộ file '{}': {e}", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(mode))
            .map_err(|e| format!("Không thể đặt quyền cho '{}': {e}", path.display()))?;
    }
    Ok(())
}

fn load_signing_key(path: &Path) -> Result<SigningKey, String> {
    let content = Zeroizing::new(
        fs::read_to_string(path)
            .map_err(|e| format!("Không thể đọc khóa riêng '{}': {e}", path.display()))?,
    );
    let decoded = Zeroizing::new(
        STANDARD
            .decode(content.trim())
            .map_err(|e| format!("Khóa riêng không phải base64 hợp lệ: {e}"))?,
    );
    let seed: Zeroizing<[u8; 32]> = Zeroizing::new(
        decoded
            .as_slice()
            .try_into()
            .map_err(|_| "Khóa riêng Ed25519 phải là seed dài đúng 32 byte.".to_string())?,
    );
    Ok(SigningKey::from_bytes(&seed))
}

/// Ký đúng các byte của file `manifest_path` bằng khóa riêng ở `key_path`
/// và ghi chữ ký base64 ra `out_sig_path`.
pub fn sign_manifest_file(
    key_path: &Path,
    manifest_path: &Path,
    out_sig_path: &Path,
) -> Result<(), String> {
    let signing_key = load_signing_key(key_path)?;
    let manifest_bytes = fs::read(manifest_path)
        .map_err(|e| format!("Không thể đọc manifest '{}': {e}", manifest_path.display()))?;
    // Kiểm tra cấu trúc manifest trước khi ký để tránh phát hành file sai hợp đồng.
    manifest::parse_and_validate(&manifest_bytes)?;
    let signature = signing_key.sign(&manifest_bytes);
    let sig_text = format!("{}\n", STANDARD.encode(signature.to_bytes()));
    if let Some(parent) = out_sig_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Không thể tạo thư mục '{}': {e}", parent.display()))?;
    }
    fs::write(out_sig_path, sig_text)
        .map_err(|e| format!("Không thể ghi chữ ký '{}': {e}", out_sig_path.display()))?;
    Ok(())
}

/// Xác minh file `manifest_path` với file chữ ký `sig_path` bằng khóa công khai nhúng
/// (`pub_spec == "builtin"`) hoặc đọc từ file `pub_spec`.
pub fn verify_manifest_file(
    pub_spec: &str,
    manifest_path: &Path,
    sig_path: &Path,
) -> Result<manifest::Manifest, String> {
    let pubkey = if pub_spec == "builtin" {
        manifest::embedded_pubkey()?
    } else {
        let content = fs::read_to_string(pub_spec)
            .map_err(|e| format!("Không thể đọc khóa công khai '{pub_spec}': {e}"))?;
        manifest::parse_pubkey_b64(&content)?
    };
    let manifest_bytes = fs::read(manifest_path)
        .map_err(|e| format!("Không thể đọc manifest '{}': {e}", manifest_path.display()))?;
    let sig_text = fs::read_to_string(sig_path)
        .map_err(|e| format!("Không thể đọc chữ ký '{}': {e}", sig_path.display()))?;
    manifest::parse_and_verify(&manifest_bytes, &sig_text, &pubkey)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let path =
                std::env::temp_dir().join(format!("muop-update-{label}-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn valid_manifest_bytes() -> Vec<u8> {
        br#"{"schema":1,"version":"1.1.23-23","publishedAt":"2026-12-25T10:00:00Z","notes":"test","mandatory":false,"minSupportedVersion":"1.1.0-1","assets":{"linux-amd64-server":{"file":"muop-agent-server_1.1.23-23_amd64.deb","size":123,"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}}"#.to_vec()
    }

    #[test]
    fn keygen_creates_0600_private_key_and_refuses_overwrite() {
        let dir = TempDir::new("keygen");
        let (priv_path, pub_path) = generate_keypair(&dir.0).unwrap();
        assert!(priv_path.exists());
        assert!(pub_path.exists());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&priv_path).unwrap().permissions().mode() & 0o777;
            assert_eq!(
                mode, 0o600,
                "khóa riêng phải có quyền 0600, thực tế {mode:o}"
            );
        }

        let err = generate_keypair(&dir.0).unwrap_err();
        assert!(err.contains("Không thể tạo file"), "{err}");
    }

    #[test]
    fn sign_and_verify_roundtrip_and_tamper_fails() {
        let dir = TempDir::new("sign");
        let (priv_path, pub_path) = generate_keypair(&dir.0).unwrap();
        let manifest_path = dir.0.join("latest.json");
        let sig_path = dir.0.join("latest.json.sig");

        let original = valid_manifest_bytes();
        fs::write(&manifest_path, &original).unwrap();
        sign_manifest_file(&priv_path, &manifest_path, &sig_path).unwrap();

        let pub_spec = pub_path.to_str().unwrap();
        let verified = verify_manifest_file(pub_spec, &manifest_path, &sig_path).unwrap();
        assert_eq!(verified.version, "1.1.23-23");

        let mut tampered = original;
        tampered.push(b' ');
        fs::write(&manifest_path, tampered).unwrap();
        assert!(verify_manifest_file(pub_spec, &manifest_path, &sig_path).is_err());
    }

    #[test]
    fn sign_rejects_invalid_manifest() {
        let dir = TempDir::new("invalid");
        let (priv_path, _) = generate_keypair(&dir.0).unwrap();
        let manifest_path = dir.0.join("bad.json");
        let sig_path = dir.0.join("bad.json.sig");
        fs::write(&manifest_path, br#"{"schema":9,"version":"1.1.23-23"}"#).unwrap();
        assert!(sign_manifest_file(&priv_path, &manifest_path, &sig_path).is_err());
        assert!(!sig_path.exists());
    }
}
