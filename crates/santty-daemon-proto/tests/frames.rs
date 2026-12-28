use base64::{Engine, engine::general_purpose::STANDARD};
use santty_daemon_proto::{dto::*, *};
use santty_relay_proto::TunnelFrame;
use serde_json::Value;
mod common;
use common::roundtrip;

#[test]
fn swift_frames() {
    let herdr: Value = serde_json::from_str(include_str!(
        "../../../contracts/corpus/binary/herdr_frames.json"
    ))
    .unwrap();
    for v in herdr.as_array().unwrap() {
        let frame = HerdrBridgeFrame {
            channel: v["channel"].as_u64().unwrap() as u32,
            kind: v["kind"].as_u64().unwrap() as u8,
            payload: STANDARD
                .decode(v["payloadBase64"].as_str().unwrap())
                .unwrap(),
        };
        let bytes = frame.encode().unwrap();
        assert_eq!(hex::encode(&bytes), v["encodedHex"]);
        assert_eq!(STANDARD.encode(&bytes), v["encodedBase64"]);
        assert_eq!(HerdrBridgeFrame::decode(&bytes).unwrap(), frame);
        assert!(HerdrBridgeFrame::decode(&bytes[1..]).is_err());
    }
    let mut invalid = [0; 9];
    invalid[4] = 4;
    assert!(HerdrBridgeFrame::decode(&invalid).is_err());
    invalid[4] = 0;
    invalid[5..].copy_from_slice(&16777217u32.to_le_bytes());
    assert!(HerdrBridgeFrame::decode(&invalid).is_err());
    let relay: Value = serde_json::from_str(include_str!(
        "../../../contracts/corpus/binary/relay_frames.json"
    ))
    .unwrap();
    for v in relay["frames"].as_array().unwrap() {
        let bytes = hex::decode(v["encodedHex"].as_str().unwrap()).unwrap();
        let frame =
            TunnelFrame::decode(&bytes, santty_relay_proto::DEFAULT_MAX_FRAME_BYTES).unwrap();
        assert_eq!(frame.stream_id, v["streamID"]);
        assert_eq!(frame.kind as u8, v["kind"]);
        assert_eq!(STANDARD.encode(&frame.payload), v["payloadBase64"]);
        assert_eq!(frame.encode(), bytes);
    }
}
#[test]
fn envelopes() {
    let v: Value =
        serde_json::from_str(include_str!("../../../contracts/corpus/rpc/envelopes.json")).unwrap();
    for name in ["request", "requestNoParams"] {
        roundtrip::<SanttyDaemonRPCRequest>(&v[name]);
    }
    for name in ["successResponse", "errorWithKind", "errorWithoutKind"] {
        roundtrip::<SanttyDaemonRPCResponse>(&v[name]);
    }
    roundtrip::<SanttyDaemonRPCNotification>(&v["notification"]);
    assert_eq!(SwiftRefDate::from(UnixSecsF64(978307200.25)).0, 0.25);
    let id: SwiftUuid = "deadbeef-0000-4000-8000-000000000001".parse().unwrap();
    assert_eq!(id.to_string(), "DEADBEEF-0000-4000-8000-000000000001");
}
