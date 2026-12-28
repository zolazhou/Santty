pub mod dto;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::{fmt, str::FromStr};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Ord, PartialOrd)]
pub struct SwiftUuid(Uuid);
impl SwiftUuid {
    pub fn random() -> Self {
        Self(Uuid::new_v4())
    }
}
impl fmt::Display for SwiftUuid {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "{:X}", self.0.hyphenated())
    }
}
impl FromStr for SwiftUuid {
    type Err = uuid::Error;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Uuid::parse_str(s).map(Self)
    }
}
impl Serialize for SwiftUuid {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}
impl<'de> Deserialize<'de> for SwiftUuid {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        String::deserialize(d)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
pub struct SwiftRefDate(pub f64);
impl Serialize for SwiftRefDate {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        if self.0.fract() == 0.0 && self.0.abs() < (1_u64 << 53) as f64 {
            s.serialize_i64(self.0 as i64)
        } else {
            s.serialize_f64(self.0)
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct UnixSecsF64(pub f64);
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnixMsI64(pub i64);
const REFERENCE: f64 = 978_307_200.;
impl From<UnixSecsF64> for SwiftRefDate {
    fn from(s: UnixSecsF64) -> Self {
        Self(s.0 - REFERENCE)
    }
}
impl From<SwiftRefDate> for UnixSecsF64 {
    fn from(d: SwiftRefDate) -> Self {
        Self(d.0 + REFERENCE)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HerdrBridgeFrame {
    pub channel: u32,
    pub kind: u8,
    pub payload: Vec<u8>,
}
impl HerdrBridgeFrame {
    pub const MAX: usize = 16 * 1024 * 1024;
    fn validate(kind: u8, len: usize) -> Result<(), &'static str> {
        if !matches!(kind, 0..=3 | 5) {
            return Err("unknown kind");
        }
        if len > Self::MAX {
            return Err("payload too large");
        }
        Ok(())
    }
    pub fn encode(&self) -> Result<Vec<u8>, &'static str> {
        Self::validate(self.kind, self.payload.len())?;
        let mut out = Vec::with_capacity(9 + self.payload.len());
        out.extend(self.channel.to_le_bytes());
        out.push(self.kind);
        out.extend((self.payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.payload);
        Ok(out)
    }
    pub fn decode(data: &[u8]) -> Result<Self, &'static str> {
        if data.len() < 9 {
            return Err("short header");
        }
        let len = u32::from_le_bytes(data[5..9].try_into().unwrap()) as usize;
        Self::validate(data[4], len)?;
        if len != data.len() - 9 {
            return Err("invalid length");
        }
        Ok(Self {
            channel: u32::from_le_bytes(data[..4].try_into().unwrap()),
            kind: data[4],
            payload: data[9..].to_vec(),
        })
    }
}
