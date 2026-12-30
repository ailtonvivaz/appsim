//! Opt-in, generation-local AVAudioEngine output. PCM is sensitive. Only
//! drivers and owners can read counters or page through samples.
use crate::{Control, Result, decode, wire};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const CAPACITY: u64 = 128;
const MAX_FRAMES: usize = 1024;
const MAX_PAGE: u8 = 16;
const INVALID: wire::Error = wire::Error("invalid_response");

/// A snapshot of the rolling buffer. The two IDs are zero until the first
/// captured packet. Overwrites are reported relative to each reader's cursor.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct AudioOutput {
    pub source: String,
    pub encoding: String,
    pub channels: u8,
    pub oldest: u64,
    pub latest: u64,
    /// Packets lost while a reader or another producer held the buffer.
    pub dropped: u64,
    /// Unsupported graphs or render buffers.
    pub skipped: u64,
    pub sequence: u64,
}

/// Signed, mono, little-endian 16-bit samples. Debug output excludes audio.
#[derive(Clone, PartialEq, Eq)]
pub struct Pcm(Vec<u8>);

impl Pcm {
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }

    pub fn samples(&self) -> impl ExactSizeIterator<Item = i16> + '_ {
        self.0
            .chunks_exact(2)
            .map(|pair| i16::from_le_bytes([pair[0], pair[1]]))
    }
}

impl std::fmt::Debug for Pcm {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Pcm({} frames)", self.0.len() / 2)
    }
}

impl Serialize for Pcm {
    fn serialize<S: serde::Serializer>(&self, out: S) -> std::result::Result<S::Ok, S::Error> {
        out.serialize_str(&STANDARD.encode(&self.0))
    }
}

impl<'de> Deserialize<'de> for Pcm {
    fn deserialize<D: serde::Deserializer<'de>>(input: D) -> std::result::Result<Self, D::Error> {
        let text = String::deserialize(input)?;
        let invalid = || serde::de::Error::custom("invalid PCM");
        if text.len() > (MAX_FRAMES * 2).div_ceil(3) * 4 {
            return Err(invalid());
        }
        let bytes = STANDARD.decode(text).map_err(|_| invalid())?;
        if bytes.is_empty() || bytes.len() > MAX_FRAMES * 2 || !bytes.len().is_multiple_of(2) {
            return Err(invalid());
        }
        Ok(Self(bytes))
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AudioPacket {
    /// Contiguous within this generation, across all captured engines.
    pub id: u64,
    /// Distinct engines must not be concatenated as one track.
    pub stream: u64,
    /// Monotonic host seconds for the first sample, as in VideoFrame.
    pub captured_seconds: f64,
    pub sample_rate: u32,
    pub frames: u16,
    pub pcm: Pcm,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AudioSamples {
    /// Exclusive cursor supplied by the reader.
    pub after: u64,
    /// Use as the next exclusive cursor, including after an overwrite.
    pub next: u64,
    pub more: bool,
    /// Number of overwritten packets between after and this page.
    pub lost: u64,
    pub packets: Vec<AudioPacket>,
    pub sequence: u64,
}

#[doc(hidden)]
pub fn validate(cmd: &str, args: &Value) -> wire::Result<()> {
    let invalid = wire::Error("invalid_request");
    let fields = args.as_object().ok_or(invalid)?;
    let valid = match cmd {
        "audio_output" => fields.is_empty(),
        "audio_samples" => fields.iter().all(|(key, value)| match key.as_str() {
            "after" => value.is_u64(),
            "limit" => value
                .as_u64()
                .is_some_and(|n| (1..=u64::from(MAX_PAGE)).contains(&n)),
            _ => false,
        }),
        _ => false,
    };
    valid.then_some(()).ok_or(invalid)
}

#[doc(hidden)]
pub fn checked(cmd: &str, reply: &Value) -> wire::Result<()> {
    if !reply.is_object() || reply["sequence"].as_u64().is_none_or(|v| v == 0) {
        return Err(INVALID);
    }
    match cmd {
        "audio_output" => {
            let state = AudioOutput::deserialize(reply).map_err(|_| INVALID)?;
            let oldest = if state.latest == 0 {
                0
            } else {
                state.latest.saturating_sub(CAPACITY - 1).max(1)
            };
            if state.source != "av_audio_engine"
                || state.encoding != "pcm_s16le"
                || state.channels != 1
                || state.oldest != oldest
            {
                return Err(INVALID);
            }
        }
        "audio_samples" => {
            let packets = reply["packets"].as_array().ok_or(INVALID)?;
            if packets.len() > usize::from(MAX_PAGE) || !packets.iter().all(Value::is_object) {
                return Err(INVALID);
            }
            let page = AudioSamples::deserialize(reply).map_err(|_| INVALID)?;
            if (page.packets.is_empty() && page.more) || (page.lost > 0 && !page.more) {
                return Err(INVALID);
            }
            let mut cursor = page.after.checked_add(page.lost).ok_or(INVALID)?;
            for packet in page.packets {
                cursor = cursor.checked_add(1).ok_or(INVALID)?;
                if packet.id != cursor
                    || packet.stream == 0
                    || !packet.captured_seconds.is_finite()
                    || packet.captured_seconds <= 0.0
                    || !matches!(packet.sample_rate, 44100 | 48000)
                    || usize::from(packet.frames) != packet.pcm.samples().len()
                {
                    return Err(INVALID);
                }
            }
            if page.next != cursor || (page.more && cursor == u64::MAX) {
                return Err(INVALID);
            }
        }
        _ => return Err(INVALID),
    }
    Ok(())
}

/// Check the response against this request, including the caller's page size.
#[doc(hidden)]
pub fn checked_for(cmd: &str, args: &Value, reply: &Value) -> wire::Result<()> {
    checked(cmd, reply)?;
    if cmd == "audio_samples" {
        let limit = args["limit"].as_u64().unwrap_or(u64::from(MAX_PAGE));
        let count = reply["packets"].as_array().ok_or(INVALID)?.len() as u64;
        if reply["after"] != args["after"].as_u64().unwrap_or(0)
            || count > limit
            || (reply["more"] == true && count < limit)
        {
            return Err(INVALID);
        }
    }
    Ok(())
}

impl Control {
    /// Read counters without consuming samples or starting playback.
    pub fn audio_output(&mut self) -> Result<AudioOutput> {
        decode(self.call("audio_output", "", json!({}))?)
    }

    /// Read up to 16 packets after the supplied cursor. Pass zero for the
    /// first page. Never reuse a cursor with another generation.
    pub fn audio_samples(&mut self, after: u64, limit: u8) -> Result<AudioSamples> {
        decode(self.call("audio_samples", "", json!({"after": after, "limit": limit}))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::validate_hello;

    #[test]
    fn requires_both_commands_and_offline_opt_in() {
        let mut hello = json!({"commands":[],"fidelity":{}});
        assert!(!validate_hello(&hello).unwrap().capture_audio);
        hello["capture_audio"] = true.into();
        assert!(validate_hello(&hello).is_err());
        hello["commands"] = json!(["audio_samples", "audio_output"]);
        hello["fidelity"]["audio_output"] = "partial".into();
        hello["offline"] = true.into();
        assert!(validate_hello(&hello).unwrap().capture_audio);
        for (field, value) in [
            ("offline", json!(false)),
            ("capture_audio", Value::Null),
            ("capture_audio", json!(1)),
            ("capture_audio", json!(false)),
            (
                "commands",
                json!(["audio_samples", "audio_samples", "audio_output"]),
            ),
            ("commands", json!(["audio_output"])),
            ("fidelity", json!({"audio_output":"native"})),
        ] {
            let mut bad = hello.clone();
            bad[field] = value;
            assert!(validate_hello(&bad).is_err());
        }
    }

    #[test]
    fn queries_and_counters_are_closed_and_bounded() {
        assert!(validate("audio_output", &json!({})).is_ok());
        assert!(validate("audio_output", &json!({"after":0})).is_err());
        assert!(validate("audio_samples", &json!({"after":0,"limit":16})).is_ok());
        for value in [
            json!({"limit":0}),
            json!({"limit":17}),
            json!({"limit":1.0}),
            json!({"after":-1}),
            json!({"after":null}),
            json!({"path":"x"}),
        ] {
            assert!(validate("audio_samples", &value).is_err());
        }
        let mut status = json!({"source":"av_audio_engine","encoding":"pcm_s16le","channels":1,
            "oldest":4,"latest":131,"dropped":2,"skipped":0,"sequence":1});
        assert!(checked("audio_output", &status).is_ok());
        status["oldest"] = 3.into();
        assert!(checked("audio_output", &status).is_err());
        status["oldest"] = 4.into();
        status["pcm"] = "AAA=".into();
        assert!(checked("audio_output", &status).is_err());
    }

    #[test]
    fn pcm_is_exact_and_never_printed_in_debug() {
        let packet = json!({"id":7,"stream":1,"captured_seconds":1.25,"sample_rate":48000,
                            "frames":2,"pcm":"AID/fw=="});
        let page = json!({"sequence":9,"after":3,"next":7,"lost":3,"more":true,"packets":[packet]});
        assert!(checked_for("audio_samples", &json!({"after":3,"limit":1}), &page).is_ok());
        assert!(checked_for("audio_samples", &json!({"after":2,"limit":1}), &page).is_err());
        assert!(checked_for("audio_samples", &json!({"after":3,"limit":2}), &page).is_err());
        let read = AudioSamples::deserialize(&page).unwrap();
        assert_eq!(
            read.packets[0].pcm.samples().collect::<Vec<_>>(),
            [i16::MIN, i16::MAX]
        );
        assert_eq!(json!(read), page);
        assert!(!format!("{read:?}").contains("AID/fw=="));
        for (field, value) in [
            ("id", json!(8)),
            ("frames", json!(3)),
            ("stream", json!(0)),
            ("pcm", json!("AAA!")),
            ("pcm", json!("AA==")),
            ("pcm", json!("")),
            ("sample_rate", json!(22050)),
            ("captured_seconds", json!(-1)),
            ("url", json!("x")),
        ] {
            let mut bad = page.clone();
            bad["packets"][0][field] = value;
            assert!(checked("audio_samples", &bad).is_err());
        }
        for (field, value) in [
            ("sequence", json!(0)),
            ("lost", json!(u64::MAX)),
            ("next", json!(4)),
            ("more", json!(false)),
            ("packets", json!([])),
        ] {
            let mut bad = page.clone();
            bad[field] = value;
            assert!(checked("audio_samples", &bad).is_err());
        }
    }
}
