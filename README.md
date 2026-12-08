# cam-face

Face unlock for your own Mac, with its built-in camera. You enroll your face the way Face ID does it: look straight,
then turn your head until the ring is complete. When the Mac is locked, cam-face recognizes you and types your login
password for you.

> **Read [SECURITY.md](SECURITY.md) before you install it.** This is not Apple's Face ID: there is no depth camera and
> no Secure Enclave. A still photo is blocked at a basic level, but a video or a mask can get through. The password is
> typed with keyboard events, which go to whatever has focus. Use it only on your own Mac, in places where you would
> accept these risks.

## What it does

1. **Enrollment.** About 11 face samples, stored in your login Keychain. No images are kept.
2. **Recognition.** When the Lock Screen comes back (lid open, display wake) or when you tap a key after locking,
   the camera runs for the scan time you chose (5–30 s, 12 s by default). A match needs the same face in the centre on
   3 frames, plus a blink or a small head turn.
3. **Unlock.** On a match, cam-face checks that the same session is still locked and that the Lock Screen's password
   field has focus, then types your password and Return. It checks again before every key.
4. **Safety pause.** After 3 failed scans in a row, after a restart, or when the typed password did not unlock, face
   unlock pauses until you unlock once with your password.

The interface is in English and Vietnamese. cam-face is a Dock app: closing its window keeps face unlock running, and
**Quit cam-face** (Settings › General) or Command-Q stops it. More detail is in [apps/CamFace](apps/CamFace/README.md).

## Requirements

- macOS 15 or later, Apple silicon, a built-in or attached camera.
- The Camera and Accessibility permissions (Accessibility is what lets it type the password).

## Install

1. Download `CamFace-<version>-macos-arm64.zip` from [Releases](https://github.com/vdqvinh2004/cam-face/releases),
   unzip it and move **CamFace.app** to `/Applications` or `~/Applications`.
2. macOS refuses the first launch, because the app is not notarized (this project has no Apple Developer account).
   Open it once, then choose **Open Anyway** in *System Settings › Privacy & Security*. Or, in Terminal:
   `xattr -dr com.apple.quarantine /Applications/CamFace.app`
3. On first launch cam-face downloads the face model (18 MB, the `model-1` release) and installs it only if every file
   matches the hashes built into the app. You can also choose the file yourself in the **Face** tab.
4. Follow **Overview › Setup**: allow the camera and Accessibility, enroll your face, save your password, then turn on
   **Unlock with your face**.

Each release lists the SHA-256 of its zip. The app is signed with the project's own certificate (SHA-1
`f13e5527f7f83774c9ab9f60534dbef7f2a2892b`), and in-app updates install only a release signed with that same
certificate.

## Updates

*Settings › Updates* asks GitHub for the newest release, on request or once a day if you turn that on. Nothing is
downloaded until you click Update. The download is checked against its published SHA-256, the signing certificate,
the bundle identifier and the version before it replaces the app. The replaced app is kept in
`~/Library/Application Support/cam-face/Update/previous`.

## Build from source

Xcode 16 or later (Swift 6).

```sh
sh apps/CamFace/build.sh              # fetches and checks the model, runs the self-test, builds apps/CamFace/build/CamFace.app
sh apps/CamFace/build.sh --install    # the same, then copies it to ~/Applications
sh specs/003-cam-face/check_offline.sh  # offline checks: no camera, Keychain or unlock
```

Without the project certificate the build is signed ad hoc. Each rebuild then changes the app's code hash, so macOS
asks again for the Camera, Accessibility and Keychain permissions. See [apps/CamFace](apps/CamFace/README.md#build-and-install).

## Privacy

Everything stays on the Mac. No images are stored. The face samples (vectors) and the password live in the login
Keychain, reached only through the bundled `CamFaceVault` helper. The log, `~/Library/Logs/cam-face.log`, holds
events, counts and scores only. The only network requests are the update check, an update you start, and the
one-time model download, all to github.com.

## License

- Code: [MIT](LICENSE).
- Face model: FaceLiVTv2-S, CC BY-SA 4.0, distributed separately. See [MODEL.md](apps/CamFace/model/MODEL.md),
  including the note on its training data.
- [CamKit](https://github.com/vdqvinh2004/cam-kit), the package shared with [CamLid](https://github.com/vdqvinh2004/cam-lid): MIT.
