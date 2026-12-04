# swift-roku-sas

A Swift receiver for Roku's "mobile SAS" private listening stream: the low-latency UDP audio path that the official Roku mobile app uses to play TV audio through phone headphones. It was reimplemented from the app's `LibSAS` (`SimpleAudioV2`) receiver.

It handles everything after the TV starts sending:
- UDP socket handling, including the TV changing source port mid-session
- parsing the datagrams
- recovering lost packets with the sliding-window GF(16) FEC
- sending ACKs, status, timing and FEC retry requests back to the TV
- the jitter buffer and TV-driven playout timing
- Opus decoding and packet loss concealment
- output through `AVAudioEngine`

It does not include the ECP side. Your app asks the TV to start streaming over its own ECP-2 connection, as described below.

Platforms: iOS 16, macOS 13, tvOS 16, watchOS 9 and visionOS 1, or later.

## Install

```swift
.package(url: "https://github.com/msdrigg/swift-roku-sas.git", from: "1.0.0")
// target dependency:
.product(name: "RokuSAS", package: "swift-roku-sas")
```

The package depends on [alta/swift-opus](https://github.com/alta/swift-opus) for libopus.

## Usage

```swift
import RokuSAS

guard let decoder = SASOpusDecoder() else { throw MobileSASError.decoderUnavailable }
let session = MobileSASSession(output: SASEngineOutput(), decoder: decoder) { print($0) }
session.onWatchdog = { /* nothing arrived for 20 s: tear down */ }

// Opens the UDP listener on this device's LAN address and returns its port.
let port = try await session.start(localAddress: "192.168.1.20")

// Then send ECP-2 `set-audio-output` (see below) with that address and port.

// Keep the TV's headset delay in step with the output latency:
session.setAlgorithmicDelay(milliseconds: Int((session.output.latency * 1000).rounded()))

// Later:
let stats = session.snapshot()   // datagrams, FEC recoveries, frames decoded and concealed, ...
session.stop()
```

To send the audio somewhere other than `AVAudioEngine`, conform to `SASAudioOutputDevice`. It needs an `SASOutputRing`, a latency, and `start`/`stop`. The lower layers are public too, for tools and tests:
- `SASReceiver`: link logic, with no sockets and no clock
- `SASPlayout`: the jitter buffer and playout
- `SASFecDecoder`
- `SASDataPacket` and `SASStatusPacket`

## The ECP side

Check that the TV supports mobile SAS. `query-device-capabilities` should list `mobile-sas` in its audio destinations. Then send these requests over an authenticated ECP-2 websocket (`ws://<tv>:8060/ecp-session`):

| Request | Parameters |
|---|---|
| `set-audio-output` | `audioOutput=mobile-sas`, `sasIpAddress`, `sasPort`, `sasMinVersion=SAS.minVersion`, `sasMaxVersion=SAS.maxVersion`, `guid` (a stable per-device UUID), `appBuild`, `osVersion` (for example `iOS_18.2.0`) |
| `set-mobile-pl-headset-delay` | `id=<guid>`, `delay=<ms>` |
| `mobile-sas-disconnect` | `guid=<guid>`, `devname=<guid>` |

Always send `mobile-sas-disconnect` when you stop, including on cancellation and errors. The TV keeps its own speakers muted until it gets one.

## Tests

`swift test` replays two trimmed captures of real sessions (`sas-programme-2024.bin` and `sas-session-2026.bin`). The tests check that:
- every datagram parses, and status datagrams round-trip byte for byte
- the ACK windows match the official receiver's
- every captured FEC packet re-encodes, and single and burst losses are recovered
- the playout timing behaves as the TV expects
- the programme audio decodes end to end

## Disclaimer

This is an independent implementation. It is not affiliated with or endorsed by Roku, Inc. "Roku" is a trademark of Roku, Inc.
