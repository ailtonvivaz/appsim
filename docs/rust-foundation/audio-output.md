# Record app audio with video

The offline audio tool reads PCM from supported AVAudioEngine graphs in one app generation. The recording example aligns those samples with the app's H.264 frames and creates a local QuickTime movie with AAC audio. Capture is off by default. A client needs an owner or driver credential for both reads.

## Try the silent fixture

From the repository root on Apple silicon with Xcode, Rust and Python 3 installed, choose an unused movie path and run the following commands.

```sh
cargo build --locked
fixtures/AudioOutput/build.sh
python3 examples/record_audio.py target/debug/appsim \
  build/fixtures/audio-output/Counter.app build/output.mov \
  --duration 4 --tap-id audio-start
```

The fixture uses an AVAudioPlayerNode and a mixer to render a 1 kHz test signal into memory. It requires manual rendering before starting the player. It never sends audio to a speaker. The example decodes the resulting AAC samples to verify the recording without playing it. The saved movie **does contain sound**.

The Python client starts a fresh offline generation, opens a dedicated video bridge, optionally taps the given accessibility identifier after the first keyframe, and polls audio through a separate control bridge. It stops and disposes its target before invoking the Swift muxer. Temporary media stays in a private directory beside the destination. The client publishes the completed movie with owner-only permissions and refuses to replace an existing path.

Omit `--tap-id` for a build that begins playback itself. Ordinary apps can still play sound through their normal route. Enabling capture does not mute playback. Use trusted builds and recordings you have permission to retain. Handle raw pages and movies as sensitive data.

## Negotiate capture

Send `offline: true` and `capture_audio: true` at launch, or use `appsim run` with `--offline --capture-audio`. Confirm that the control v2 `hello` reports both flags, `can_drive: true`, `fidelity.audio_output: "partial"`, and the two commands below. Reads run on the control worker and take no ticket or geometry revision. An observer cannot retrieve counts or samples. A new generation starts empty and needs a fresh opt-in.

Send `audio_output` with `{}` to inspect the rolling buffer. In Rust, call `Control::audio_output()`.

```json
{
  "sequence": 7,
  "source": "av_audio_engine",
  "encoding": "pcm_s16le",
  "channels": 1,
  "oldest": 4,
  "latest": 131,
  "dropped": 0,
  "skipped": 0
}
```

The agent retains at most 128 packets in memory. The oldest and latest packet IDs are both zero initially. They identify the inclusive retained interval once output arrives. Each producer uses a nonblocking write. `dropped` counts packets it could not enqueue due to contention. `skipped` counts observed unsupported buffers and unavailable graphs. An empty buffer alone says nothing about audio emitted through other APIs.

Send `audio_samples` with `{"after": 0, "limit": 16}` to start reading. Both arguments are optional. The exclusive cursor defaults to zero and the limit defaults to 16. Valid limits are integers from 1 through 16. Use the returned `next` for the next read. A future cursor is invalid. For example, a first page with one two-frame packet could look like this.

```json
{
  "sequence": 8,
  "after": 0,
  "next": 1,
  "more": false,
  "lost": 0,
  "packets": [
    {
      "id": 1,
      "stream": 1,
      "captured_seconds": 2345.125,
      "sample_rate": 48000,
      "frames": 2,
      "pcm": "AID/fw=="
    }
  ]
}
```

- Each reader owns its cursor. Reading a page leaves it available to other authorized readers. When a cursor falls behind the buffer, `lost` counts overwritten packet IDs before the returned page. `more` means additional packets were available at the instant of the read.
- `sequence` orders control responses. Packet IDs increase independently across all observed engines. The generation-local `stream` identifies a particular engine.
- Each packet holds 1–1024 mono frames of signed 16-bit little-endian PCM in standard padded base64. Decode exactly `2 * frames` bytes. In Rust, `Control::audio_samples(after, limit)` validates the page and provides `packet.pcm.as_bytes()` and `packet.pcm.samples()`.
- `captured_seconds` is the monotonic host time for the first sample. Compare it with the H.264 frame timestamps from the [video stream](protocol.md). A mixer tap without a host timestamp uses its callback time minus the buffer duration. For manual offline rendering it records the time of the render call. An app exporting audio faster than real time has no corresponding live playback clock.

## Coverage and limits

For a running graph the adapter observes the existing mixer feeding the output node on bus zero. The app keeps priority if it already owns that tap or installs one later. In manual offline mode the adapter reads successful `renderOffline:toBuffer:error:` results directly. It never requests microphone permission, opens an input device, records host audio, or captures another process. A request for an engine's input node excludes that engine from further capture.

Supported buffers use mono or stereo Float32 or Int16 at 44.1 or 48 kHz, interleaved or planar, with at most 16,384 frames per render. Stereo is averaged to mono and samples are clipped to PCM16. Direct output without a mixer, app-owned tap buses, ad hoc graph rewiring, other manual rendering paths, AVAudioPlayer, AVPlayer, WebKit media, system sounds and other audio APIs have no general coverage guarantee. This tool provides no measurement of speaker latency.

The example accepts one engine, one sample rate, one H.264 format, a 32 MiB video budget and 1–8 whole seconds. It preserves frame times and fills gaps in the audio timeline with silence. It tolerates up to 10 ms of delivery jitter, bounded by half a packet. It rejects missing signal, packet loss, overlapping audio, incompatible formats and resolution changes. A client supporting longer sessions must renew its lease, drain pages continuously and decide how to represent losses or multiple streams.

## Acceptance checks

Run `python3 tests/audio_output.py` after building the fixture and the engine. The checks cover opt-in, credential boundaries, invalid requests, a silent manual graph, post-mix gain, cursor replay and overwrite, independent generations, application tap ownership and the local H.264/AAC movie. The muxer checks both track durations, decodes audio in memory and verifies every decoded video frame against its source presentation time.
