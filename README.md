<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-dark.png">
  <img src="docs/assets/icon-light.png" alt="CamFace app icon" width="128" height="128">
</picture>

# CamFace

**Look at your Mac. It unlocks.**

A menu bar app that unlocks your own Mac with your face through the built-in camera, the way Face ID unlocks an
iPhone. Everything stays on the Mac.

[![Download the latest release](https://img.shields.io/github/v/release/vdqvinh2004/cam-face?style=for-the-badge&label=Download&logo=apple&color=F28C28)](https://github.com/vdqvinh2004/cam-face/releases/latest)

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[Install](#install) · [Features](#features) · [Security](SECURITY.md) · [Privacy](#privacy) · [Build](#build-from-source)

</div>

> [!WARNING]
> **Not Face ID. Read [SECURITY.md](SECURITY.md) before you install it.** A normal camera has no depth sensor: a photo
> or an obvious phone screen is blocked, but a video or a mask can get through. Your password is typed as key events
> to the Lock Screen. Use it only on your own Mac.

## Features

**Pipeline.** Apple Vision face and landmark detection, five-point similarity alignment to 112×112, then
[FaceLiVTv2-S](apps/CamFace/model/MODEL.md) (FP32 Core ML, about 2 ms) gives a 512-D embedding. On LFW, at the app's
threshold of 0.45, it accepted 0 of 3,000 stranger pairs and missed 7.9 % of same-person pairs
([measurements](apps/CamFace/model/MODEL.md#measured-on-lfw)). The model is downloaded on first launch and checked
against pinned hashes.

- **Enrollment:** a Face ID-style ring of about 11 embeddings. No images are kept.
- **Scan:** starts on wake, lid open, or input at the Lock Screen after a manual lock; runs 5–30 s (12 s default).
- **Match:** the face nearest the centre scores ≥ 0.45 on 3 consecutive clean frames, plus a liveness cue: a blink, or a head turn
  (12° of Vision yaw) in which a homography fitted to eyes, brows and lips leaves the nose off the plane, as a flat
  photo or screen cannot. Clumped glass glare, or a device held up to the camera, on 3 frames refuses the scan.
  Thresholds are uncalibrated: this stops a still photo and an obvious phone or tablet, not a good video or a mask.
- **Delivery:** the password and embeddings live in the login Keychain, reached only through the bundled
  `CamFaceVault` helper. On a match CamFace checks through `CGSessionCopyCurrentDictionary` that the same session is
  still locked on the console, waits for loginwindow to turn on Secure Input, then posts HID key events, re-checking
  both before every key.
- **Pause:** after 3 failed matches, a restart, or a typed password that did not unlock, face unlock waits for one
  password unlock. Password and Touch ID always work.
- Menu bar icon (can be hidden), a Lock Screen progress badge, *Launch at login*, English and Tiếng Việt.

## Install

Requires **macOS 15 or later on Apple silicon** and a camera. CamFace has no Apple Developer ID, so macOS blocks the
first launch. You do these steps once.

1. Download `CamFace-<version>-macos-arm64.dmg` from the
   [latest release](https://github.com/vdqvinh2004/cam-face/releases/latest).
2. Open it. In the window that appears, drag **CamFace** onto **Applications**.
3. Open CamFace **from Applications**, not from the disk image or Downloads: a copy opened elsewhere
   cannot update itself. macOS says it cannot verify the app: click **Done**, not *Move to Trash*.
4. Open **System Settings › Privacy & Security**, scroll down, click **Open Anyway** next to CamFace and confirm with
   your password. CamFace opens.

<details>
<summary>Or clear the block in Terminal</summary>

```sh
xattr -dr com.apple.quarantine /Applications/CamFace.app
```

</details>

<details>
<summary>Check the download first (recommended: CamFace holds your password)</summary>

Each release's notes list the disk image's SHA-256.

```sh
shasum -a 256 ~/Downloads/CamFace-*-macos-arm64.dmg                  # must match the release notes
codesign -dv --verbose=2 /Applications/CamFace.app 2>&1 | grep Authority   # Authority=CamLid Release Signing
```

</details>

**Updates** install from *Settings › Updates*, checked against the same certificate, so you do not repeat these steps.

### Quick start

Settings › Unlock shows a setup list. Follow it:

1. Allow the **camera** and **Accessibility** (Accessibility lets CamFace type the password).
2. The face model (18 MB, [model-1](https://github.com/vdqvinh2004/cam-face/releases/tag/model-1)) downloads on first
   launch and is checked against pinned hashes. Then **Enroll Face** and **Test Recognition**.
3. Settings › Password: type your Mac password and click **Check and Save**.
4. Turn on **Unlock with your face** and **Launch at login**, then **Lock Screen to Try**.

To stop, turn off **Unlock with your face** or quit CamFace. Your password still unlocks the Mac.

## Privacy

- No images are stored. Face samples (vectors) and the password live in the login Keychain, reached only through the
  bundled `CamFaceVault` helper.
- The log (`~/Library/Logs/cam-face.log`) holds events, counts, scores and elapsed timings only.
- Network use: the update check, an update you start and the one-time model download, all to github.com.

## Build from source

Requires Xcode 26 or later (Swift 6).

```sh
sh apps/CamFace/build.sh                # fetches the model, runs the self-test, builds apps/CamFace/build/CamFace.app
sh apps/CamFace/build.sh --install      # the same, then copies it to ~/Applications
sh specs/003-cam-face/check_offline.sh  # offline checks: no camera, Keychain or unlock
```

An ad-hoc build changes the code hash, so macOS asks again for Camera, Accessibility and Keychain access after each
rebuild. More in [apps/CamFace](apps/CamFace/README.md).

## Limitations

- No depth or infrared sensor: a video or a mask can pass, and a twin or close relative may
  ([MODEL.md](apps/CamFace/model/MODEL.md#measured-on-lfw)).
- macOS has no API that ties typed keys to one lock or session.
- The Lock Screen badge and some lock checks use undocumented macOS interfaces.
- Tested on one Mac. Apple silicon only.

## License

Code: MIT, see [LICENSE](LICENSE). The face model, FaceLiVTv2-S, is CC BY-SA 4.0 and distributed separately
([MODEL.md](apps/CamFace/model/MODEL.md)). Report security problems privately ([SECURITY.md](SECURITY.md)).

---

<div align="center"><sub>
Part of the Cam apps: <a href="https://github.com/vdqvinh2004/cam-lid">CamLid</a> ·
<a href="https://github.com/vdqvinh2004/cam-notch">CamNotch</a> · <b>CamFace</b>, built on <a href="https://github.com/vdqvinh2004/cam-kit">CamKit</a>.
</sub></div>
