//! One lossless-structure gate for every catalog writer and recovery snapshot.
//! Unsupported system versions remain independent of malformed local JSON.
use anyhow::Result;
use serde::Deserialize;
use serde_json::Value;
use std::{
    fmt,
    fs::OpenOptions,
    io::{self, Read},
    os::unix::fs::OpenOptionsExt,
    path::Path,
};

const MAX_CATALOG_BYTES: u64 = 32 * 1024 * 1024;
pub(super) const MAX_SELECTION_BYTES: usize = 16 * 1024 * 1024;

pub(super) fn read(path: &Path) -> io::Result<Vec<u8>> {
    read_bounded(path, MAX_CATALOG_BYTES)
}

pub(super) fn selection_bytes(path: &Path) -> io::Result<Vec<u8>> {
    read_bounded(path, MAX_SELECTION_BYTES as u64)
}

/// Check the opened object and the actual count. Avoid allocation based on
/// untrusted metadata and never wait on a special file masquerading as JSON.
fn read_bounded(path: &Path, limit: u64) -> io::Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(0x100 | 4)
        .open(path)?; // Darwin O_NOFOLLOW | O_NONBLOCK
    let meta = file.metadata()?;
    if !meta.is_file() || meta.len() > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "expected bounded regular file",
        ));
    }
    let mut data = Vec::with_capacity(meta.len() as usize);
    file.take(limit + 1).read_to_end(&mut data)?;
    if data.len() as u64 != meta.len() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "input size changed during read",
        ));
    }
    Ok(data)
}

/// Reject duplicate keys at every depth instead of silently discarding unknown
/// fields during any catalog rewrite. Apple remains the owner of the open JSON schema.
pub(super) fn parse(bytes: &[u8]) -> Result<Value> {
    anyhow::ensure!(
        bytes.len() as u64 <= MAX_CATALOG_BYTES,
        "catalog exceeds size limit"
    );
    struct Unique(Value);
    impl<'de> Deserialize<'de> for Unique {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
            struct Visitor;
            impl<'de> serde::de::Visitor<'de> for Visitor {
                type Value = Unique;
                fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                    f.write_str("JSON without duplicate object keys")
                }
                fn visit_bool<E: serde::de::Error>(
                    self,
                    v: bool,
                ) -> std::result::Result<Unique, E> {
                    Ok(Unique(Value::Bool(v)))
                }
                fn visit_i64<E: serde::de::Error>(self, v: i64) -> std::result::Result<Unique, E> {
                    Ok(Unique(v.into()))
                }
                fn visit_u64<E: serde::de::Error>(self, v: u64) -> std::result::Result<Unique, E> {
                    Ok(Unique(v.into()))
                }
                fn visit_f64<E: serde::de::Error>(self, v: f64) -> std::result::Result<Unique, E> {
                    serde_json::Number::from_f64(v)
                        .map(|n| Unique(Value::Number(n)))
                        .ok_or_else(|| E::custom("non-finite number"))
                }
                fn visit_str<E: serde::de::Error>(self, v: &str) -> std::result::Result<Unique, E> {
                    Ok(Unique(v.into()))
                }
                fn visit_string<E: serde::de::Error>(
                    self,
                    v: String,
                ) -> std::result::Result<Unique, E> {
                    Ok(Unique(v.into()))
                }
                fn visit_unit<E: serde::de::Error>(self) -> std::result::Result<Unique, E> {
                    Ok(Unique(Value::Null))
                }
                fn visit_none<E: serde::de::Error>(self) -> std::result::Result<Unique, E> {
                    Ok(Unique(Value::Null))
                }
                fn visit_seq<A: serde::de::SeqAccess<'de>>(
                    self,
                    mut a: A,
                ) -> std::result::Result<Unique, A::Error> {
                    let mut out = Vec::new();
                    while let Some(v) = a.next_element::<Unique>()? {
                        out.push(v.0)
                    }
                    Ok(Unique(Value::Array(out)))
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut a: A,
                ) -> std::result::Result<Unique, A::Error> {
                    let mut out = serde_json::Map::new();
                    while let Some(k) = a.next_key::<String>()? {
                        if out.contains_key(&k) {
                            return Err(serde::de::Error::custom("duplicate JSON object key"));
                        }
                        out.insert(k, a.next_value::<Unique>()?.0);
                    }
                    Ok(Unique(Value::Object(out)))
                }
            }
            d.deserialize_any(Visitor)
        }
    }
    Ok(serde_json::from_slice::<Unique>(bytes)?.0)
}
