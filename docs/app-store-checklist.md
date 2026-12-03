# EarProof – App Store submission

## Done in the project
- tvOS 27 minimum, bundle ID `com.palsearproof.app`, version 1.0 (build 1)
- App icon (layered, 1280×768 + 400×240) and Top Shelf images
- `PrivacyInfo.xcprivacy`: no tracking, no data collected; declares UserDefaults (CA92.1), file timestamps (C617.1), system boot time (35F9.1)
- `ITSAppUsesNonExemptEncryption = false` (HTTPS and SHA-256 only)
- Local-network usage text for the "Add my files" upload screen
- iCloud key-value entitlement for the sitting history
- Release configuration archives cleanly (unsigned test)

## You need to do
1. **Team ID.** Put `DEVELOPMENT_TEAM = XXXXXXXXXX` in `Secrets.xcconfig`, run `xcodegen generate`.
2. **App Store Connect → create the app.** Name `EarProof` (taken names are refused there), platform tvOS, bundle ID `com.palsearproof.app`. Register the ID with the **iCloud** capability (key-value storage).
3. **Archive and upload.** Xcode → Product → Archive → Distribute App → App Store Connect.
4. **Privacy policy URL** (required). One page is enough: no accounts, no analytics, no data collected; Jamendo's API is contacted for song search and download; results stay on the device and in the user's iCloud.
5. **Screenshots** 1920×1080 (1–10): pick songs, listening, score dashboard, analyser. Take them in the tvOS simulator.
6. **Jamendo terms.** The built-in client ID is for non-commercial use, so keep the app free with no ads or in-app purchases. All users share its 35,000 requests a month. Ask Jamendo for a higher quota if the app grows.

## Listing text (draft)
**Name** EarProof  
**Subtitle** Can you hear lossless?  
**Promotional text** Blind-test lossless against 320, 256 and 128 kbps on your own Apple TV, then see how well you really hear.  
**Description**  
EarProof is a blind listening test for your living room. Pick songs from Jamendo's free Creative Commons catalogue or add your own FLAC files. EarProof makes the lossy versions itself from the lossless original, with the same encoder every time, matches their loudness and shuffles them for each song. Switch between versions A, B, C and D while the song keeps playing, then rank them. At the end a gauge shows your score, the exact chance of getting it by guessing, and where your hearing stops.  
• Instant, sample-aligned switching with no change in timing  
• Level-matched, randomised and fair  
• Live analyser to see the sound change  
• Genre and mood browsing, plus your own FLAC files  
• No account, no ads, no tracking  
**Keywords** lossless,flac,hearing test,audio,blind test,abx,bitrate,mp3,hi-fi,audiophile,headphones  
**Category** Music (secondary: Utilities)  
**Age rating** 4+  
**Price** Free

## App Privacy answers
Data collection: **No data collected**. Tracking: **No**.

## Notes for App Review
- No login needed; the app works on first launch with a built-in Jamendo client ID.
- To test: choose "Quick pick", press "Start listening", listen, rank versions A–D, press Next. The Reveal screen shows the score.
- The "Add my files" screen starts a short-lived local web server (PIN-protected) so users can send FLAC files from a phone. It runs only while that screen is open, which is why the local-network permission is requested.
- Audio is processed on device. Songs are downloaded over HTTPS from Jamendo.

## Risks to check before you submit
- **LAME is LGPL.** It ships as a separate dynamic framework with its licence text and source in the public repo, which is the usual way to meet the LGPL on the App Store. Mention LAME in the app (Settings → About does). If you want certainty, ask a lawyer about LGPL and App Store terms.
- **Creative Commons "ND" tracks** (no derivatives): the app makes temporary lossy copies on device for a private listening test and never shares them. This looks like personal use, but check Jamendo's terms.
- **Local network prompt** appears the first time "Add my files" opens. Keep the review note above in the submission.
- **iCloud**: without the capability on the App ID, history is kept locally only (the code falls back), but signing may fail until the capability is added.
- **Name**: "EarProof" had no exact match on the US App Store when checked; App Store Connect is the final check.
- **Size target** (spec: under 5 MB): the unpacked app is 5.9 MB, mostly the icon at 2x. The App Store download is smaller.
- **Untested on hardware**: run a full 10-song sitting on a real Apple TV, with HDMI and with Bluetooth, before submitting.
