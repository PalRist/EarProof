# EarProof

**A blind listening test for Apple TV. Can you really hear the difference between lossless and compressed audio?**

EarProof is a small, single-purpose tvOS app written in SwiftUI. Its only third-party code is the [LAME](https://lame.sourceforge.io) MP3 encoder (LGPL), built as a separate framework. You pick songs, then listen to each one in four hidden versions: the lossless original and three MP3 encodes at 320, 256 and 128 kbps. You switch between versions A, B, C and D while the song keeps playing, and rank them. Your answers stay hidden until the end, where a gauge shows your score, the exact chance that guessing would do at least as well, and where your hearing stops.

> Status: pre-release. Built for tvOS 27. Not yet tested on every Apple TV model.

## Screenshots

| Pick songs | Listen and rank |
| --- | --- |
| ![Pick songs: your sitting panel, search, browse tabs and shelves of songs with Add 10 buttons](screenshots/01-pick-songs.png) | ![Listen and rank: four hidden versions A to D, each with its own rank button](screenshots/02-listening.png) |
| **Live analyser** | **Results** |
| ![Analyser: live spectrum, levels and playback details](screenshots/03-analyser.png) | ![Results: score gauge, where your hearing stops, hit rate per quality and confusion grid](screenshots/04-results.png) |
| **My files** | |
| ![My files: QR code to send FLAC files from a phone, live upload status, and the files with their format details](screenshots/05-my-files.png) | |

## How the test stays fair

- **One source per song.** All four versions come from the same lossless FLAC. The Apple TV makes the lossy versions itself, with the same fixed encoder settings every time (LAME MP3, constant bitrate, quality 0, joint stereo).
- **Level-matched.** Each version's integrated loudness (ITU-R BS.1770, the measure behind EBU R128) is measured over the whole song and matched to the lossless one. This is always on, because louder sounds better. All four then play at least 1 dB below full scale (more if a decoded MP3 overshoots), so no version clips at the output.
- **Sample-aligned.** Versions are aligned by cross-correlation, so switching changes the sound and never the timing. A song that can't be aligned cleanly is refused.
- **Bitrate-checked.** Each encode's measured bitrate must be within 2% of its target before the test starts.
- **Randomised per song.** A–D are shuffled with a Fisher–Yates shuffle on the system random number generator, and the assignment stays in memory until the results screen.
- **Fake-lossless detection.** A spectrum check on download flags FLAC files that were made from lossy sources.
- **Exact statistics.** The score is 100 × (5 − average distance) ÷ 5. The "beat guessing" mark and the chance-by-guessing figure are computed exactly from the distribution of random rankings, not approximated.

## Features

- Pick any number of songs, up to a limit the app enforces. Browse by tab: **For you** (curated "Fresh & New", Jamendo featured, your last sitting, songs that fooled you), **Revealing** (acoustic, jazz, classical, instrumental, quiet and dense material where lossy coding is easier to hear), **Trending**, **Genres**, **Moods** and **Mine** (your files, any public Jamendo playlist).
- Every shelf has an "Add 10" button; Quick pick fills the sitting at random from the open tab's shelves.
- Search Jamendo. Shelves load only when they come into view, and Jamendo responses are cached for 24 hours.
- **Add your own FLAC files** from a phone or computer: the app runs a PIN-protected local web server only while its "My files" screen is open, stops it after 10 wrong PINs, and drops an upload that sends nothing for 30 seconds.
- Instant switching between versions (a clean cut, no crossfade; all versions play in step), with restart and ±15 s seeking.
- The next song is prepared in the background while the current one plays. Downloaded songs are kept, so a new sitting with them starts without downloading again (Settings shows the space used and can clear it).
- A live **analyser** (spectrum, peak and RMS level, playback details). Encoding details such as codec, bitrate and measured bandwidth can be revealed on request, and the results screen flags songs where you looked.
- Results dashboard: score gauge, "where your hearing stops" per quality pair, hit rate per quality, confusion grid, per-song detail. History of the last 20 sittings is kept locally and in iCloud key-value storage.
- Warns when audio goes out over Bluetooth, which re-encodes it and can hide differences.

## Music source

Songs come from [Jamendo](https://www.jamendo.com), whose catalogue is Creative Commons licensed. EarProof only lists tracks that allow download, return a FLAC file and start with the `fLaC` signature. It uses a Jamendo API client ID registered for **non-commercial** use, so the app is free, with no ads or in-app purchases. Anyone can enter their own client ID in Settings.

Apple Music and Spotify can't provide lossless audio an app is allowed to process, which is why they aren't used.

## Privacy

No accounts, no analytics, no tracking, no backend. See [docs/privacy-policy.md](docs/privacy-policy.md).

## Requirements

- Xcode 27 and the tvOS 27 SDK (the LAME source is included in `ThirdParty/`; nothing to install)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- A free Jamendo developer client ID: <https://devportal.jamendo.com>

## Build and run

```sh
git clone https://github.com/PalRist/EarProof.git && cd EarProof

# 1. Secrets (git-ignored)
cp Secrets.example.xcconfig Secrets.xcconfig
#    edit Secrets.xcconfig: JAMENDO_CLIENT_ID and your DEVELOPMENT_TEAM

# 2. Check that the Jamendo ID works
scripts/check-jamendo.sh

# 3. Generate the Xcode project and open it (`scripts/run-tests.sh` runs the scoring, encode, align, loudness, queue and upload checks on a Mac)
xcodegen generate
open EarProof.xcodeproj
```

Choose an Apple TV simulator or device and run. The **client ID** is the short value in the Jamendo portal, not the longer client secret.

## Project layout

```
EarProof/
  App/       app entry, SittingController (the test state machine), SongQueue (preparing songs ahead)
  Audio/     SongPreparer (download, transcode, align, level-match),
             PlaybackEngine (four players in step), SpectrumAnalyzer
  Jamendo/   API client, local FLAC library and upload server, settings, Keychain
  Model/     data model and scoring maths
  Views/     Pick songs, Listen, Reveal (results), Settings, Local files
Config/      xcconfig files (Debug / TestFlight / Release)
scripts/     check-jamendo.sh, generate-app-icon.swift
docs/        privacy policy, App Store checklist
project.yml  XcodeGen project definition
```

The app icon is drawn in code: edit `scripts/generate-app-icon.swift` and run it against `EarProof/Assets.xcassets` to regenerate the layers.

## Limits and honest caveats

- Switching is sample-aligned and level-matched, but the test is only as good as your output chain. Use HDMI or a wired connection to a good system, not TV speakers or Bluetooth.
- Files sent from a phone and kept downloads live in the app's cache, so tvOS may delete them when storage runs low.
- Some Jamendo tracks are licensed "no derivatives". EarProof makes temporary lossy copies on your device for a private listening test and never shares them.

## Third-party code

- **LAME 3.100** (MP3 encoder), in `ThirdParty/lame-3.100`, licensed under the LGPL. It is built as its own dynamic framework (`LAMEEncoder.framework`) and embedded in the app, so it can be replaced with a modified build. Source and licence: [`ThirdParty/lame-3.100/COPYING`](ThirdParty/lame-3.100/COPYING). The build configuration (`config.h`) is hand-written. Upstream: <https://lame.sourceforge.io>.

## License

Source code (except `ThirdParty/`): [Mozilla Public License 2.0](LICENSE). In short, you may use, modify and ship it, including in closed-source and App Store apps. If you change a file from this project and distribute the result, you must share your changes to that file under the MPL. The "EarProof" name and icon are not licensed for reuse in forks. Music remains under each artist's Creative Commons licence.
