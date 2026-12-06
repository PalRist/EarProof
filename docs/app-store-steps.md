# EarProof – step by step to the App Store

Status: Apple asked for more information (Guideline 2.1) on the first submission. Steps 1–6 resolve that.
Everything marked **You** needs your Apple ID, your hardware or your decision; Claude cannot do it.

## What is already done (no action)
- Jamendo client ID is built into every configuration (Debug, TestFlight, Release) via the git-ignored `Secrets.xcconfig`. Verified: the Release build settings contain it, so the reviewer's Quick pick works with no setup.
- Signing team, bundle ID `com.palsearproof.app`, privacy manifest, export-compliance flag, icons, entitlements.
- Review-note and listing text: `docs/app-store-checklist.md`.

## 1. You – record the demo on a real Apple TV
- Install the build on the Apple TV (Xcode → Run on device, or TestFlight).
- Record the screen: capture card on the HDMI output, or Xcode → Window → Devices and Simulators → your Apple TV → Open Console is NOT enough; use a capture card or a Mac that can mirror the Apple TV.
- Show, in order: launch → Quick pick 5 songs → Start listening → Preparing → Listen (switch A–D, rank, Next) → score screen → open a song detail → Settings (Diagnostics log).
- Keep it 2–4 minutes. No login, user content or purchases exist, so none are needed.

## 2. You – test the exact build on hardware
- Archive Release, install it, run a full sitting of 5+ songs with HDMI. Apple reviews on physical devices; a crash is an instant rejection.

## 3. You – bump the build number if the rejected build was already uploaded
- In `project.yml` change `CURRENT_PROJECT_VERSION` (now 2) to a higher number, then `xcodegen generate`.
- Claude can make this edit if you ask.

## 4. You – archive and upload
- Xcode → Product → Archive → Distribute App → App Store Connect → Upload.
- Wait for the processing e-mail (5–30 minutes), then pick the new build under the app version.

## 5. You – answer Apple in App Store Connect
- Open the app → App Review → the rejection message → Reply. Paste the written answers (items 2–7) and attach the screen recording.
- Paste the same text into App Information → App Review Information → Notes.
- Item 7 answer: no in-app purchases.

## 6. You – check the listing
- Privacy policy URL is live (host `docs/privacy-policy.md`, e.g. GitHub Pages) and entered under App Privacy.
- App Privacy answers: Data not collected, no tracking.
- Screenshots: real in-app screens at 1920×1080 (pick, listening, score, analyser); not just the title or icon (Guideline 2.3.3).
- Age rating 4+, category Music, price Free.

## 7. You – resubmit
- Select the build, press "Submit for Review" (or reply and let Apple continue the existing review).
- Review normally takes 1–3 days.

## If Apple rejects again
- Paste the new message to Claude. Typical follow-ups: Jamendo licensing proof (point to each track's Creative Commons licence in the app and on jamendo.com), LAME LGPL question (separate framework + public source), local-network prompt explanation (the "Add my files" screen).

## Not for this release
- No donation / "buy me a coffee" button: Guideline 3.1.1 requires in-app purchase for tips.
