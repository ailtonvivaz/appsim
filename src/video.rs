//! A video subscription owns a dedicated control bridge. The bridge's stdout
//! changes framing exactly once, immediately after its JSON success envelope.
use crate::{
    ClientError, Control, Geometry, Pipe, Result, decode, malformed, transport::Timed, wire,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{self, BufRead, BufReader, Read};
use std::os::fd::AsFd;
use std::time::{Duration, Instant};

/// The current or last video producer for the generation. A closed client
/// can race with the final socket write. Neither state implies app failure.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamState {
    Idle,
    Running,
    ReaderClosed,
    SetupFailed,
    NoFrames,
    EncodeFailed,
    EncodeTimeout,
    InvalidFrame,
    WriteFailed,
}

/// Counters reset for each admitted producer and vanish on app exit. A
/// complete socket write does not establish delivery to the final decoder.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, serde::Serialize)]
pub struct StreamStatus {
    pub subscription: u64,
    pub state: StreamState,
    pub frames: u64,
    pub keyframes: u64,
    /// Duplicate captures suppressed. Older producers omit this counter.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unchanged: Option<u64>,
    pub capture_misses: u64,
    pub dropped: u64,
    pub timeouts: u64,
    /// Encoder resets after a timed out frame, excluding orientation changes.
    pub restarts: u64,
}

impl StreamStatus {
    #[doc(hidden)]
    pub fn from_reply(value: Value) -> Result<Self> {
        let status: Self = decode(value)?;
        if (status.state == StreamState::Idle) != (status.subscription == 0)
            || (status.subscription == 0
                && (status.capture_misses != 0 || status.dropped != 0 || status.frames != 0))
            || (status.subscription == 0
                && (status.timeouts != 0 || status.unchanged.unwrap_or(0) != 0))
            || status.timeouts.checked_sub(status.restarts)
                != Some(u64::from(status.state == StreamState::EncodeTimeout))
            || status.keyframes > status.frames
            || (status.keyframes == 0) != (status.frames == 0)
        {
            return Err(malformed());
        }
        Ok(status)
    }
}

/// Initial H.264 stream parameters. Re-read geometry and use the decoder's
/// new parameter sets after a rotation. A static surface can remain silent.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
pub struct VideoInfo {
    pub points: [f64; 2],
    pub pixels: [u32; 2],
    pub scale: u8,
    /// Requested capture rate. The encoder may emit fewer frames.
    pub fps: u8,
}

/// One H.264 Annex B access unit. The next read reuses its storage.
pub struct VideoFrame<'a> {
    pub keyframe: bool,
    /// Monotonic host seconds at capture. This is not a wall-clock time.
    pub captured_seconds: f64,
    pub bytes: &'a [u8],
}

/// Drop this handle to release only the video bridge. It holds no renewal
/// authority and does not stop the app. No frames are saved to disk.
pub struct VideoStream {
    pipe: Option<Pipe>,
    info: VideoInfo,
    bytes: Vec<u8>,
    first: bool,
}

fn supported(hello: &Value, scale: u8) -> Result<()> {
    let stream = hello["commands"]
        .as_array()
        .is_some_and(|list| list.iter().any(|c| c == "stream"));
    let scaled = match hello.get("stream_scales") {
        None => scale == 1,
        Some(scales) => {
            let list = scales.as_array().ok_or_else(malformed)?;
            if !list.iter().all(Value::is_u64) {
                return Err(malformed());
            }
            list.iter().any(|n| n == scale)
        }
    };
    if stream && scaled {
        Ok(())
    } else {
        Err(ClientError("unsupported".into()))
    }
}

impl VideoInfo {
    fn parse(value: Value, geometry: &Geometry, fps: u8, scale: u8) -> Result<Self> {
        if value["codec"] != "h264" || value["format"] != "annexb" || !geometry.valid() {
            return Err(malformed());
        }
        let info: Self = decode(value)?;
        if info.fps != fps
            || info.scale != scale
            || info.pixels.contains(&0)
            || info.pixels
                != info
                    .points
                    .map(|n| (n * f64::from(scale)).round() as u32 & !1)
        {
            return Err(malformed());
        }
        if info.points != [geometry.width, geometry.height] {
            return Err(ClientError("stale_geometry".into()));
        }
        Ok(info)
    }
}

impl Control {
    /// Limit custom app drawing independently of video. Zero restores normal drawing.
    pub fn app_rate(&mut self, fps: u8) -> Result<()> {
        if !matches!(fps, 0 | 30..=60) {
            return Err(ClientError("invalid_request".into()));
        }
        self.set_rate("app_rate", fps)
    }

    /// Limit the active producer without reopening video. Zero restores
    /// the subscription rate. The next subscription starts uncapped.
    pub fn stream_rate(&mut self, fps: u8) -> Result<()> {
        if fps > 60 {
            return Err(ClientError("invalid_request".into()));
        }
        self.set_rate("stream_rate", fps)
    }

    fn set_rate(&mut self, name: &str, fps: u8) -> Result<()> {
        if !self.hello["commands"]
            .as_array()
            .is_some_and(|list| list.iter().any(|cmd| cmd == name))
        {
            return Err(ClientError("unsupported".into()));
        }
        if self.call(name, "", json!({"fps":fps}))?["fps"] != fps {
            return Err(malformed());
        }
        Ok(())
    }

    /// Inspect video from the control channel without waking the encoder.
    pub fn stream_status(&mut self) -> Result<StreamStatus> {
        StreamStatus::from_reply(self.call("stream_status", "", json!({}))?)
    }

    /// Open a separate authenticated subscription on this generation. The
    /// original connection remains available for input and observations.
    /// Pass a capture rate from 1 to 60 and a scale from 1 to 3.
    pub fn video(&self, fps: u8, scale: u8) -> Result<VideoStream> {
        if !(1..=60).contains(&fps) || !(1..=3).contains(&scale) {
            return Err(ClientError("invalid_request".into()));
        }
        supported(&self.hello, scale)?;
        let mut video = self.client.connect(&self.target)?;
        if video.hello["build"] != self.hello["build"] {
            return Err(malformed());
        }
        supported(&video.hello, scale)?;
        let geometry = video.surface()?.geometry;
        let mut args = json!({"fps":fps});
        if scale != 1 {
            args["scale"] = scale.into();
        }
        let mut request = self.client.request(Some(&self.target), "stream", "", args);
        request.v = 2;
        let info = VideoInfo::parse(video.pipe.exchange(&request)?, &geometry, fps, scale)?;
        // Preserve bytes read ahead with the JSON response, including a
        // complete first keyframe in the same pipe write.
        Ok(VideoStream {
            pipe: Some(video.pipe),
            info,
            bytes: Vec::new(),
            first: true,
        })
    }
}

impl VideoStream {
    pub fn info(&self) -> VideoInfo {
        self.info
    }

    /// Wait up to `idle` for the first byte. An idle timeout returns
    /// `Ok(None)` and leaves the stream usable. Once a frame begins, its
    /// header and body share a two-second deadline. EOF, a truncated frame,
    /// or a framing error closes this subscription. Reconnect explicitly.
    pub fn next_frame(&mut self, idle: Duration) -> Result<Option<VideoFrame<'_>>> {
        let end = Instant::now()
            .checked_add(idle)
            .filter(|_| !idle.is_zero())
            .ok_or_else(|| ClientError("invalid_request".into()))?;
        let pipe = self
            .pipe
            .as_mut()
            .ok_or_else(|| ClientError("disconnected".into()))?;
        match receive(&mut pipe.output, &mut self.bytes, self.first, end) {
            Ok(Some((keyframe, captured_seconds))) => {
                self.first = false;
                Ok(Some(VideoFrame {
                    keyframe,
                    captured_seconds,
                    bytes: &self.bytes,
                }))
            }
            Ok(None) => Ok(None),
            Err(e) => {
                self.pipe = None;
                Err(e.into())
            }
        }
    }
}

fn receive(
    input: &mut BufReader<Timed<impl Read + AsFd>>,
    bytes: &mut Vec<u8>,
    first: bool,
    idle_end: Instant,
) -> wire::Result<Option<(bool, f64)>> {
    input.get_mut().until(Some(idle_end));
    match input.fill_buf() {
        Ok([]) => return Err(wire::Error("disconnected")),
        Err(e) if e.kind() == io::ErrorKind::TimedOut => return Ok(None),
        Err(e) => return Err(e.into()),
        Ok(_) => {}
    }
    input
        .get_mut()
        .until(Some(Instant::now() + Duration::from_secs(2)));
    wire::read_video_frame(input, &mut [0; 13], bytes, first).map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::unix::net::UnixStream;

    fn unit(size: u32, key: u8, captured: f64) -> Vec<u8> {
        let mut data = size.to_le_bytes().to_vec();
        data.push(key);
        data.extend(captured.to_le_bytes());
        data.extend([0, 0, 0, 1, 0x65]);
        data
    }

    #[test]
    fn stream_counters_are_projected_and_consistent() {
        let valid = json!({"state":"running", "subscription":1, "frames":14,
                           "keyframes":2, "dropped":1, "capture_misses":0,
                           "timeouts":1, "restarts":1});
        let mut extra = valid.clone();
        extra["content"] = "private".into();
        assert_eq!(json!(StreamStatus::from_reply(extra).unwrap()), valid);
        for (field, bad) in [
            ("state", json!("unrecognized")),
            ("state", json!("encode_timeout")),
            ("timeouts", json!(0)),
            ("restarts", json!(0)),
            ("state", json!("idle")),
            ("subscription", json!(0)),
            ("keyframes", json!(15)),
            ("keyframes", json!(0)),
            ("capture_misses", json!(-1)),
            ("dropped", json!(true)),
            ("frames", json!("14")),
        ] {
            let mut value = valid.clone();
            value[field] = bad;
            assert_eq!(StreamStatus::from_reply(value), Err(malformed()));
        }
    }

    #[test]
    fn advertisement_and_stream_header_are_bound_to_the_requested_profile() {
        let mut hello = json!({"commands":["geometry","stream"]});
        assert!(supported(&hello, 1).is_ok());
        assert!(supported(&hello, 3).is_err());
        hello["stream_scales"] = json!([1, 3, 4]);
        assert!(supported(&hello, 3).is_ok());
        hello["stream_scales"] = json!([3, true]);
        assert_eq!(supported(&hello, 3), Err(malformed()));
        let surface = Geometry {
            width: 393.,
            height: 852.,
            revision: 8,
        };
        let header = json!({"codec":"h264","format":"annexb","scale":3,"fps":30,
                          "points":[393,852],"pixels":[1178,2556],"future":true});
        let parse = |value| VideoInfo::parse(value, &surface, 30, 3);
        assert_eq!(parse(header.clone()).unwrap().pixels, [1178, 2556]);
        for (key, val) in [
            ("pixels", json!([1179, 2556])),
            ("codec", json!("other")),
            ("scale", json!(2)),
            ("format", json!(false)),
            ("points", json!([393])),
            ("fps", json!(31)),
        ] {
            let mut bad = header.clone();
            bad[key] = val;
            assert_eq!(parse(bad), Err(malformed()));
        }
        let mut changed = header;
        changed["points"] = json!([852, 393]);
        changed["pixels"] = json!([2556, 1178]);
        assert_eq!(parse(changed).unwrap_err().0, "stale_geometry");
    }

    #[test]
    fn idle_and_read_ahead_preserve_the_first_keyframe_and_its_successor() {
        let (a, mut b) = UnixStream::pair().unwrap();
        let mut stream = BufReader::new(Timed::private(a).unwrap());
        let mut body = vec![];
        let deadline = || Instant::now() + Duration::from_millis(50);
        stream.get_mut().until(Some(deadline()));
        b.write_all(&[b"{}\n".to_vec(), unit(5, 1, 4.), unit(5, 0, 4.25)].concat())
            .unwrap();
        let _: Value = wire::read(&mut stream, 64).unwrap();
        assert!(!stream.buffer().is_empty());
        assert_eq!(
            receive(&mut stream, &mut body, true, deadline()),
            Ok(Some((true, 4.)))
        );
        assert_eq!(body, [0, 0, 0, 1, 0x65]);
        assert_eq!(
            receive(&mut stream, &mut body, false, deadline()),
            Ok(Some((false, 4.25)))
        );
        assert_eq!(receive(&mut stream, &mut body, false, deadline()), Ok(None));
        b.write_all(&unit(5, 0, 4.5)).unwrap();
        assert_eq!(
            receive(&mut stream, &mut body, false, deadline()),
            Ok(Some((false, 4.5)))
        );
        drop(b);
        assert_eq!(
            receive(&mut stream, &mut body, false, deadline()),
            Err(wire::Error("disconnected"))
        );
    }

    #[test]
    fn reject_partial_and_malformed_frames_before_exposing_any_bytes() {
        let parse = |bytes: &[u8]| {
            wire::read_video_frame(&mut &bytes[..], &mut [0; 13], &mut Vec::new(), true)
        };
        let mut bad = unit(5, 1, 0.);
        for cut in 0..bad.len() {
            assert_eq!(parse(&bad[..cut]), Err(wire::Error("disconnected")));
        }
        bad[13] = 1;
        for input in [
            bad,
            unit(0, 1, 0.),
            unit(4, 1, 0.),
            unit(wire::IMAGE_LIMIT as u32 + 1, 1, 0.),
            unit(5, 0, 0.),
            unit(5, 2, 0.),
            unit(5, 1, -1.),
            unit(5, 1, f64::NAN),
            unit(5, 1, f64::INFINITY),
        ] {
            assert_eq!(parse(&input), Err(wire::Error("stream_failed")));
        }
    }
}
