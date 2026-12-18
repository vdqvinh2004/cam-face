# CamFace app

The user-space app. It unlocks the owner's own locked macOS session with the built-in camera, by typing the
login password as key events sent to this session's `loginwindow`. Read [SECURITY.md](../../SECURITY.md) first.

## How it works

1. **Recognition.**
   - the built-in camera runs at 640×480 (falling back to 1280×720), and at most 20 frames/s are
     processed. A face narrower than 60 px is rejected as `too_small`, so at VGA the furthest usable
     distance is about half of what it is at 720p. The owner's first unlocks at VGA (2026-12-07, 2/2, about 2 s each) had
     no `too_small` rejection. If `too_small` becomes common in the log, return to 1280×720 in
     `FaceCamera.start` (`source/FaceEngine.swift`);
   - Apple Vision finds faces and landmarks; only the face nearest the centre is used;
   - five-point alignment;
   - FaceLiVTv2-S FP32 Core ML ([model/MODEL.md](model/MODEL.md), CC BY-SA 4.0);
   - a ring enrollment that saves 11 samples only after the ring is complete. Stop, timeout or lock
     leaves the previous enrollment in place. The helper updates an existing Keychain item in place.
2. **Storage.** The gallery and the login password live in the login Keychain, reached only through
   the `CamFaceVault` helper: service
   `local.camface.app`, accounts `face-gallery` and `login-password`. The password is checked with
   OpenDirectory before it is saved. No images are stored.
3. **When an episode starts.** Scanning starts on its own when the Lock Screen comes back with the
   display: lid open, or wake from display sleep (`trigger=wake`, retried once if the camera is
   still starting). After a manual lock it starts on keyboard or mouse input at least 3 s after
   locking (`trigger=activity`), never on the lock itself, because the owner is still in front of the
   camera when they lock and walk away. Input starts at most one scan per lock or wake: after a scan
   fails, the keys the owner types for the password do not start another one. The scan time is set in **Settings → Unlock → Face
   scan time**: 5, 8, 12 (default), 20 or 30 s. The episode window is the scan time plus 3 s.
4. **Match.** A match needs a score ≥ 0.45 on at least 3 consecutive clean frames, plus a liveness cue: a blink, or a head
   turn that proves depth: after at least
   12° of Vision yaw, a homography fitted to the eyes, brows and lips must leave the nose well off that plane
   compared with the eyes' own jitter, in one direction, and the nose offset must track the yaw (`depth=`,
   `pose_frames=` in Activity). A photo or screen stays on its plane however it is tilted. A match without that cue counts as `nomatch`. The scan follows the face nearest the centre; if that
   switches to another face, the score falls below threshold, a frame is rejected, or a screen cue appears,
   the streak and liveness start over. `hits` still counts all matching frames for diagnostics. Two deny cues
   end the scan as `nomatch` once either is seen on 3 frames: clipped glare in one clump on the cheeks or
   lower forehead (the eye band is skipped, since glasses reflect the screen), and a rectangle that holds the
   face and is 1.5–8 times its area (a phone or tablet held up). The sheen cue (a tinted reflection) was dropped in 1.4.2: real faces measured 0.06–0.11 and a phone
   screen 0.03–0.05, so no threshold could tell them apart. A screen-moiré cue is only measured and logged (`moire=median/max`): the strongest bin of the face centre's spectrum over its frequency ring's median,
   since a screen's pixel grid beating against the camera's leaves sharp peaks that skin does not. The scan uses the Mac's own camera, or else a USB camera or Continuity
   Camera, never a virtual camera.
5. **Typing the password.** On a match, the app runs the episode preflight (same user, same audit
   session, still locked, within 15 s, single candidate). It then reads the password and posts
   Command-Right and Command-Delete (to empty the field; both are the same key on every layout), the
   password and Return, all to this session's `loginwindow` (`postToPid`), never to the HID tap, so no
   key can reach another app after an unlock.
   Before **each** key it checks again that the same session is still locked. Before the first
   password key it waits up to 2 s for Secure Input (the password field is up) and logs `field_ready`,
   but types either way. The first key also waits, up to 2 s, until the owner has not pressed a key for 0.5 s
   (`owner_typing`), so it never lands in the middle of the owner's own typing. If either check fails, typing stops before the rest of the password and Return are sent,
   and the log records `DELIVERY_ABORTED`. If the Mac is still locked at that point, face unlock
   pauses. A `com.apple.screenIsUnlocked` notification confirms the unlock.
   While scanning, a separate Face ID badge shows at the top centre of the Lock Screen, 10 pt below
   the notch. It is kept apart from the notch, which is left free. It reads
   "Scanning" and gives short hints for framing, distance, lighting and blinking, then shows "Recognized" or
   "No match" / "No face seen" / "Password needed" (in the app language). Drawing above
   the Lock Screen needs a private SkyLight space (no public API exists). The badge never takes focus or
   mouse input. `APP_READY … lock_badge=false` means the space could not be created; unlocking still works.
6. **Safety pause.** Face unlock pauses until the owner unlocks once with the password, in any of
   these cases:
   - after 3 `nomatch` episodes in a row;
   - after the Mac restarts (the boot time changed);
   - when the typed password did not unlock within 8 s. If the stored password is no longer correct
     at the next manual unlock, it is deleted.

CamFace is a menu bar app, like every Cam app: no Dock icon (`LSUIElement`). It keeps running in the background, and face
unlock works only while it runs. **Launch at login** (Settings → General, also offered in the setup list) keeps it
running after a restart. **Quit CamFace** in the menu, in Settings → General, or Command-Q while its window is active,
stops it until CamFace is opened again. Opening CamFace while it runs shows Settings. At launch, Settings opens by
itself only while setup is unfinished, so a login launch shows nothing but the menu bar icon. Turning off **Show in
menu bar** (Settings → General) hides that icon too: CamFace keeps unlocking, and opening it again from
Spotlight or Finder shows Settings.

## Interface, language and updates

The interface follows **CamKit**, the standard every Cam app follows
([cam-kit](https://github.com/vdqvinh2004/cam-kit), see its `DESIGN.md`): status labels, notice cards and the empty state come from CamKit.

- Menu bar icon (`source/MenuBar.swift`): the Face ID symbol when on, dimmed when off, with a warning badge when
  paused or setup is unfinished. Any click opens one short menu: Settings…, Activity…, Check for Updates…, About
  CamFace, Quit CamFace. There is no dashboard; the face unlock switch is in Settings → Unlock.
- **Settings** (Command-,) is a native preference window with a toolbar, General first and Updates last:
  **General** (language, open at login, quit), **Unlock** (state, setup list, unlock switch, scan time, lock to try),
  **Face** (model, ring enrollment, test), **Password**, **Activity** (log), **Updates**. It keeps the last pane.
- Language: English or Vietnamese, following the system unless chosen in Settings → General. Strings are
  English keys in `source/Resources/Localizable.xcstrings`; CamKit carries its own.
- Updates: CamKit's GitHub release updater, the same in every Cam app. It reads public releases of
  `vdqvinh2004/cam-face`, downloads `CamFace-<version>-macos-arm64.zip`, checks its SHA-256, the signature
  (pinned leaf certificate), bundle ID and version, then swaps the app after it quits. Installing waits while
  the camera is scanning or enrolling. The daily check is on by default in CamFace (CamKit's default is off);
  a release it finds puts a dot on the menu bar icon and *Update to x.y.z…* at the top of the menu, which opens
  Settings → Updates. With the icon hidden there is no other notice: opening CamFace again goes to
  Settings → Updates while an update waits. Nothing installs without the Update click. Until that repository has a release, the check reports "No published
  release was found".
- Face model: `build.sh` bundles `model/` (downloaded by `model/fetch.sh`). A release build leaves it out and downloads the model on launch while it is missing (or the owner clicks Download or chooses the file) from the
  `model-1` release asset (or to choose the file), and installs it in
  `~/Library/Application Support/cam-face/Model` only if every file matches the pinned hashes
  (`source/ModelStore.swift`).

The icon is `icon/AppIcon.icon` (Icon Composer format): an orange (cam) with the Face ID mark, on the same cream
(Light) and night-with-stars (Dark) tiles as CamLid. `swift icon/make-app-icon.swift icon` draws it, with the peel,
leaf and tiles copied from CamLid's icon script. `build.sh` compiles it with `actool`.

The log is `~/Library/Logs/cam-face.log`. It holds events, counts, scores and elapsed timings only: no images,
vectors or password. In `EPISODE_RESULT`, `camera_ms`, `first_frame_ms` and `first_hit_ms` are measured from the
camera start request, including queue wait. `stop_ms` is camera shutdown time and `elapsed_ms` is the whole scan
through the result callback, before password delivery. A dash means the scan did not reach that stage.
Settings live in UserDefaults `local.camface.app`: `enabled`, `guard` (the pause state) and `boot`.

## Build and install

```sh
sh apps/CamFace/build.sh --install   # self-test including all 8 model fixtures, sign, copy to ~/Applications
```

`build.sh` fetches and checks the model (`model/fetch.sh`), builds the SwiftPM package (`Package.swift`, with
CamKit pinned to an exact version), copies the `CamFace_CamFace` and `CamKit_CamKit` resource bundles into
`Contents/Resources`, and sets the version (`version=` at the top of the script).

The script signs with `CAMFACE_SIGN_IDENTITY`, or the project certificate (`F13E5527…`) if it is present, else
ad hoc. The project certificate has no Team ID (there is no Apple Developer account), so the login
keychain trusts each binary by cdhash. All Keychain access therefore goes through `CamFaceVault`
(`vault/Vault.swift`), which is copied into `Contents/Helpers`. `build.sh` recompiles it only when its
source changes, so after one "Always Allow" per item, app rebuilds no longer ask. The vault serves only a
parent process that satisfies CamFace's designated requirement; `build.sh` checks that it refuses a
shell. `CamFace --vault-probe` reports whether the items exist without reading them.

## Setup

1. Open `CamFace.app`.
2. Settings opens at **Unlock**. In **Setup**:
   - press **Allow Camera**;
   - press **Request Accessibility** and enable CamFace in System Settings → Privacy & Security →
     Accessibility;
   - quit and reopen the app if the status does not update.
3. In **Settings → Face**, press **Enroll Face**: look straight, then turn your head until the ring is green. Use
   **Test Recognition** to check, and blink during the check.
4. In **Settings → Password**, type the Mac password and press **Check and Save**.
5. In **Settings → Unlock**, turn on **Unlock with your face**, and in **Settings → General** turn on **Launch at login**.
6. Press **Lock Screen to Try** (menu or Settings → Unlock; or Control-Command-Q). Wait about 3 s, tap Shift or move the
   mouse, then look at the camera and blink.

### Measuring presentation errors without unlocking

Use **Test Recognition**, not Lock Screen, with consenting participants. Count each entire trial once,
including timeouts. Use the same trial plan before and after, covering different lights and displays.
Record only opaque IDs and the terminal `TEST_END` result, never media or credentials. Keep the CSV
outside the repo. Header: `split,person,display,light,kind,outcome`. Use `tune` or `test`, a participant ID,
a display ID (`-` for none), a lighting label, `owner|stranger|photo|video`, and `match|nomatch|unavailable`.
Keep participants and displays disjoint between tuning and held-out tests. For an owner-only check without
calibration use just `test`; results then apply to that setup only. Run from the repository root:

```sh
python3 -B specs/003-cam-face/check_presentations.py /path/to/trials.csv
```

Compare held-out owner non-acceptances and stranger/photo/video acceptances separately. Unavailable
trials are counted and displayed. Synthetic tests check policy, not accuracy against real videos.

## Releases

`sh apps/CamFace/release.sh` builds `dist/CamFace-<version>-macos-arm64.zip` (without the model, for in-app updates),
the same app as the drag-to-install `CamFace-<version>-macos-arm64.dmg` (CamKit's `make-dmg.sh`, needs `uv`), and the
`model-1` asset `facelivtv2-s-fp32.mlmodelc.zip`, each with a `.sha256`. It needs the project certificate,
because in-app updates accept only an app signed with it.

## Results

Two face unlocks of the owner's session on macOS 27.0.1 (2026-12-07): the camera worked while locked, and HID
typing (including Command-A) was accepted at the Lock Screen.

## Known gaps

- No control round yet (covered camera, photo, another person); the failure and restart pauses and the
  lid-open (`wake`) trigger are untested on the device.
- The match threshold 0.45 is checked on LFW ([MODEL.md](model/MODEL.md#measured-on-lfw)): no stranger in the 6,000 standard
  pairs reached it, and over 16.5 million pairs of different names only twins, sisters, label errors and one unclear pair
  did. That is one photo against one, not a rate for your camera. The liveness thresholds (blink 0.65/0.85, turn 12°,
  depth 0.25, pose r 0.6) are uncalibrated. A video or a mask can pass.
- Not verified on the device yet: typing through `loginwindow` (`postToPid`), which replaced HID typing
  on 2026-12-08. Swift copies of the password are not zeroized.
- The spoof cues (screen glare, a phone or tablet outline: 3 frames each) are first estimates and
  barely tested against real photos or screens; a scan they fail logs `denied=glare` or `denied=device` and
  counts as a no-match.
- If typing stops mid-way while the Mac is still locked, the typed characters stay in the field.
  Clear the field before typing the password by hand.
- `CGSSessionScreenIsLocked` and the audit-session key are undocumented hints. The lock-screen badge uses
  private SkyLight calls (`SLSSpaceCreate`, absolute level 400) and is unverified on macOS 27.
