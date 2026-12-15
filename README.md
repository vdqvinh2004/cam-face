<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-dark.png">
  <img src="docs/assets/icon-light.png" alt="cam-face app icon" width="128" height="128">
</picture>

# cam-face

**Look at your Mac. It unlocks.**

A native macOS menu bar app that unlocks your own Mac with your face, using the built-in camera, the way Face ID
unlocks an iPhone.

[![Latest release](https://img.shields.io/github/v/release/vdqvinh2004/cam-face?include_prereleases&label=release)](https://github.com/vdqvinh2004/cam-face/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
![macOS 15+](https://img.shields.io/badge/macOS-15%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)

[Download](#installation) · [Features](#features) · [Security](SECURITY.md) · [Privacy](#privacy) · [Build](#building-from-source)

</div>

> [!WARNING]
> **Not Face ID. Read [SECURITY.md](SECURITY.md) before you install it.** An ordinary camera has no depth sensor:
> a still photo and an obvious phone or tablet are blocked at a basic level, but a video or a mask can get through.
> The password is typed as synthetic key events sent to the Lock Screen. Signed with the project's own certificate, not notarized by Apple,
> tested on one Mac. Use it only on your own Mac.

## Why cam-face

A MacBook without Touch ID, or a Mac whose keyboard is out of reach, asks for the password every time it wakes.
cam-face watches the Lock Screen, recognizes you with the camera and types your password for you, then steps aside.
Everything stays on the Mac.

## Features

- **Face ID-style enrollment.** Look straight, then turn your head until the ring is complete. About 11 face samples
  are stored in your login Keychain; no images are kept.
- **Unlock on wake.** Open the lid or wake the display and the scan starts by itself. After you lock the Mac yourself,
  tap a key or move the mouse. A match needs your face in the centre on 3 frames, plus a blink or a small head turn,
  and no sign of a screen: glare on the face or a phone or tablet outline around it fails the scan.
  The scan time is yours to choose (5–30 s, 12 s by default).
- **Careful typing.** Keys go only to the Lock Screen (macOS's `loginwindow`), never to whatever app has focus.
  cam-face clears the password field first, checks before every key that the same session is still locked, and
  waits while you are typing yourself.
- **Safety pause** after 3 failed scans in a row, after a restart, or when the typed password did not unlock: face
  unlock waits until you unlock once with your password, like Touch ID.
- **Menu bar icon.** It shows the state (on, off, paused or setup needed); a click opens a short menu: Settings,
  Activity, Check for Updates, About and Quit. A small badge at the top of the Lock Screen says Scanning, Recognized or No match.
- **Runs in the background** with no Dock icon, and with no menu bar icon if you turn off **Show in menu bar**.
  **Launch at login** keeps face unlock ready after a restart.
- **Updates from GitHub releases**, checked before they are installed (Settings › Updates).
- **English and Tiếng Việt** in Settings › General › Language, following macOS by default.

## Installation

Requires **macOS 15 or later on Apple silicon**, and a built-in or attached camera.

1. Download `CamFace-<version>-macos-arm64.zip` from [Releases](https://github.com/vdqvinh2004/cam-face/releases). Each
   release's notes list the zip's SHA-256 and the certificate fingerprint; check them before you run it.
2. Unzip it and move **CamFace.app** to `/Applications`.
3. macOS refuses the first launch because the app is not notarized. Open it once, then *System Settings › Privacy &
   Security › Open Anyway*, or run `xattr -dr com.apple.quarantine /Applications/CamFace.app`.

### Quick start

1. Open `/Applications/CamFace.app`; its icon appears in the menu bar and Settings › Unlock shows the setup list.
2. Allow the **camera** and **Accessibility** (Accessibility lets cam-face type the password).
3. On first launch cam-face downloads the face model (18 MB, the
   [model-1](https://github.com/vdqvinh2004/cam-face/releases/tag/model-1) release) and checks it against pinned
   hashes; if that fails, click **Download** or **Choose File…** in Settings › Face. Then click **Enroll Face**, then
   **Test Recognition** and blink.
4. Settings › Password: type your Mac password and click **Check and Save**.
5. Turn on **Unlock with your face** and **Launch at login**, then click **Lock Screen to Try**.

To stop face unlock, turn off **Unlock with your face** in Settings › Unlock, or choose **Quit cam-face** in the menu or in
Settings › General. Until cam-face runs again, only your password unlocks the Mac.

### Updating

*Check for Updates…* opens Settings › Updates, where *Check for Updates* asks GitHub for the newest release. The same
tab checks once a day (on by default; turn it off there). When a newer release is found, the menu bar icon gets a dot
and the menu starts with *Update to x.y.z…*. With the icon hidden, the update shows in Settings › Updates, which
opening cam-face again goes to while an update waits. Nothing is downloaded until you click *Update*. The download must match
its published SHA-256, the signing certificate of the installed app, the bundle identifier and the version before it
replaces the app. Installing waits while the camera is scanning or enrolling. The replaced app is kept in
`~/Library/Application Support/cam-face/Update/previous`.

## Privacy

Everything stays on the Mac. No images are stored. The face samples (vectors) and the password live in the login
Keychain, reached only through the bundled `CamFaceVault` helper, which serves only cam-face itself. The log,
`~/Library/Logs/cam-face.log`, holds events, counts and scores only: no images, vectors or passwords.

The network use is the update check (GitHub's public releases API, no account or cookies, when you ask and once a day
unless you turn that off), an update you start, and the one-time model download, all to github.com.

## Building from source

Requires Xcode 26 or later (Swift 6).

cam-face uses [CamKit](https://github.com/vdqvinh2004/cam-kit), the Cam Group package shared with
[CamLid](https://github.com/vdqvinh2004/cam-lid) and [CamNotch](https://github.com/vdqvinh2004/cam-notch) (design components, language switch, About window, GitHub release
updates). SwiftPM fetches it at the pinned version.

```sh
sh apps/CamFace/build.sh              # fetches and checks the model, runs the self-test, builds apps/CamFace/build/CamFace.app
sh apps/CamFace/build.sh --install    # the same, then copies it to ~/Applications
sh specs/003-cam-face/check_offline.sh  # offline checks: no camera, Keychain or unlock
```

Without the project certificate the build is signed ad hoc. Each rebuild then changes the app's code hash, so macOS asks
again for the Camera, Accessibility and Keychain permissions. `apps/CamFace/release.sh` builds the release assets and
needs the project certificate. `apps/CamFace/icon/make-app-icon.swift` draws the icon. More detail is in
[apps/CamFace](apps/CamFace/README.md).

cam-face has no third-party code dependencies besides the face model.

## Limitations

- Not Face ID: no depth or infrared sensor, so a video or a mask can pass. On public LFW photos the model
  scores 99.73 %, and no stranger passed 0.45 except twins, sisters and one unclear pair; that is not a rate for
  your camera, and a twin or close relative may pass ([MODEL.md](apps/CamFace/model/MODEL.md#measured-on-lfw)).
- The password is typed as synthetic key events. They go to the Lock Screen process only, but macOS has no API that
  ties them to one lock or one session.
- The Lock Screen badge and some lock checks use undocumented macOS interfaces, which may change.
- Tested on one Mac. Not notarized: macOS asks you to approve the first launch.
- Apple silicon only.

## Contributing

Issues and pull requests are welcome. Run `sh specs/003-cam-face/check_offline.sh` before you send a change. Report
security problems privately as described in [SECURITY.md](SECURITY.md), not in public issues.

## License

Code: MIT, see [LICENSE](LICENSE). The face model, FaceLiVTv2-S, is CC BY-SA 4.0 and distributed separately; see
[MODEL.md](apps/CamFace/model/MODEL.md), including the note on its training data.
