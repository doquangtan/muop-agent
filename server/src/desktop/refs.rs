//! Mã tham chiếu ổn định trong một phiên, dạng base64url không đệm của
//! `<busName>|<objectPath>`. Cả hai thành phần D-Bus đều không chứa dấu `|`.

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use zbus::{names::BusName, zvariant::ObjectPath};

const MAX_REF_LEN: usize = 4096;
const INVALID: &str = "Mã tham chiếu đối tượng desktop không hợp lệ";

fn validate(bus: &str, path: &str) -> Result<(), &'static str> {
    if BusName::try_from(bus).is_err() || ObjectPath::try_from(path).is_err() {
        return Err(INVALID);
    }
    Ok(())
}

pub fn encode(bus: &str, path: &str) -> Result<String, &'static str> {
    if bus.len() + 1 + path.len() > MAX_REF_LEN / 4 * 3 {
        return Err(INVALID);
    }
    validate(bus, path)?;
    Ok(URL_SAFE_NO_PAD.encode(format!("{bus}|{path}")))
}

pub fn decode(reference: &str) -> Result<(String, String), &'static str> {
    if reference.len() > MAX_REF_LEN {
        return Err(INVALID);
    }
    let bytes = URL_SAFE_NO_PAD.decode(reference).map_err(|_| INVALID)?;
    let raw = std::str::from_utf8(&bytes).map_err(|_| INVALID)?;
    let (bus, path) = raw.split_once('|').ok_or(INVALID)?;
    validate(bus, path)?;
    Ok((bus.to_owned(), path.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        for (bus, path) in [
            (":1.42", "/org/a11y/atspi/accessible/42"),
            ("org.a11y.atspi.Registry", "/"),
        ] {
            let code = encode(bus, path).unwrap();
            assert_eq!(decode(&code).unwrap(), (bus.into(), path.into()));
            assert_eq!(encode(bus, path).unwrap(), code);
        }
    }

    #[test]
    fn rejects_invalid_encoding_and_components() {
        for input in ["", "+/", "???", "YWJj=", "YW Jj", "_w"] {
            assert!(decode(input).is_err());
        }
        for raw in [
            ":1.2",
            "|/",
            "abc|/",
            ":1.2|",
            ":1.2|relative",
            ":1.2|//",
            ":1.2|/a|b",
            ":1.2|/../b",
            ":1.2|/a-b",
            ":1.2|/a\0",
        ] {
            assert!(decode(&URL_SAFE_NO_PAD.encode(raw)).is_err(), "{raw:?}");
        }
        assert!(encode(":1.2", "/a b").is_err());
        let path = format!("/{}", "a".repeat(MAX_REF_LEN));
        assert!(encode(":1.2", &path).is_err());
        assert!(decode(&URL_SAFE_NO_PAD.encode(format!(":1.2|{path}"))).is_err());
    }
}
