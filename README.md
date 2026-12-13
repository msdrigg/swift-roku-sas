# swift-roku-sas

A Swift receiver for Roku's "mobile SAS" private listening stream — the low-latency UDP audio path that the official Roku mobile app uses to play TV audio through headphones. Reimplemented from the app's `LibSAS` (`SimpleAudioV2`) receiver.

Extracted from and used by [Roam](https://github.com/msdrigg/roam), a third-party Roku remote app for iOS, macOS, watchOS, and visionOS. If you want a complete reference integration — particularly for the ECP-2 control side — see `Roam/AudioPlayer/MobileSAS/MobileSASPrivateListening.swift` in the [Roam repository](https://github.com/msdrigg/roam).

<img src="docs/roam-headphones.png" alt="Roam remote with Headphones Mode enabled" width="600">

## Scope

### What it does

`RokuSAS` handles everything once the TV begins sending audio:

- UDP socket management, including the TV changing source port mid-session
- Parsing incoming SAS datagrams
- Recovering lost packets with the sliding-window GF(16) FEC decoder
- Sending ACKs, status, timing, keepalives, and FEC retry requests back to the TV
- Jitter buffering and TV-driven playout timing
- Opus decoding and packet loss concealment
- Audio output through `AVAudioEngine`

### What it does not do

This package does not implement the ECP-2 control connection. Your app is responsible for asking the TV to start, adjust, and stop streaming over its own ECP-2 websocket, as outlined in [The ECP Side](#the-ecp-side).

## Requirements

- iOS 16+, macOS 13+, tvOS 16+, watchOS 9+, or visionOS 1+
- Swift 6.0 (Swift Package Manager)
- No external dependencies (Opus decoding uses Apple's AudioToolbox via `AVFoundation`)

## Installation

Add `swift-roku-sas` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/msdrigg/swift-roku-sas.git", from: "1.0.0"),
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "RokuSAS", package: "swift-roku-sas"),
        ]
    ),
]
```

## Usage

```swift
import RokuSAS

guard let decoder = SASOpusDecoder() else { throw MobileSASError.decoderUnavailable }
let session = MobileSASSession(output: SASEngineOutput(), decoder: decoder) { print($0) }
session.onWatchdog = { /* nothing arrived for 20 s: tear down */ }

// Opens the UDP listener on this device's LAN address and returns its bound port.
let port = try await session.start(localAddress: "192.168.1.20")

// Then send ECP-2 `set-audio-output` (see below) with that address and port.

// Keep the TV's headset delay in step with the output latency:
session.setAlgorithmicDelay(milliseconds: Int((session.output.latency * 1000).rounded()))

// Later:
let stats = session.snapshot()   // datagrams, FEC recoveries, frames decoded and concealed, ...
session.stop()
```

### Custom audio output

To route decoded audio somewhere other than `AVAudioEngine`, conform to `SASAudioOutputDevice`. Conforming types provide an `SASOutputRing`, an output `latency`, and `start()` / `stop()` methods.

### Lower-level components

The lower layers are public for tools, diagnostics, and tests:

- `SASReceiver` — link-layer logic with no sockets and no clock
- `SASPlayout` — jitter buffer and TV-driven playout
- `SASFecDecoder` — sliding-window GF(16) FEC decoder
- `SASDataPacket` and `SASStatusPacket` — wire-format parsing and serialization

## The ECP Side

Before starting a stream, verify that the TV supports mobile SAS: `query-device-capabilities` should list `mobile-sas` in its audio destinations.

Once the UDP listener is bound, send the following requests over an authenticated ECP-2 websocket (`ws://<tv>:8060/ecp-session`):

| Request | Parameters |
| --- | --- |
| `set-audio-output` | `audioOutput=mobile-sas`, `sasIpAddress`, `sasPort`, `sasMinVersion=SAS.minVersion`, `sasMaxVersion=SAS.maxVersion`, `guid` (a stable per-device UUID), `appBuild`, `osVersion` (for example `iOS_18.2.0`) |
| `set-mobile-pl-headset-delay` | `id=<guid>`, `delay=<ms>` |
| `mobile-sas-disconnect` | `guid=<guid>`, `devname=<guid>` |

> **Important:** Always send `mobile-sas-disconnect` when stopping a session, including on cancellation and errors. The TV keeps its own speakers muted until it receives one.

For a reference implementation of the ECP-2 side, see `Roam/AudioPlayer/MobileSAS/MobileSASPrivateListening.swift` in [Roam](https://github.com/msdrigg/roam).

## Tests

Run the test suite with:

```sh
swift test
```

The tests replay two trimmed captures of real sessions (`sas-programme-2024.bin` and `sas-session-2026.bin`) and verify that:

- Every datagram parses, and status datagrams round-trip byte for byte
- The ACK windows match the official receiver's
- Every captured FEC packet re-encodes, and single and burst losses are recovered
- The playout timing behaves as the TV expects
- The programme audio decodes end to end

## License

Copyright (C) 2026 Scott Driggers.

swift-roku-sas is licensed under the GNU General Public License, version 3 (`GPL-3.0-only`). See [LICENSE](LICENSE). If you distribute an app that includes this package, the GPL's terms, including making the corresponding source available, apply to that app as a whole.

## Disclaimer

This is an independent implementation. It is not affiliated with or endorsed by Roku, Inc. "Roku" is a trademark of Roku, Inc.
