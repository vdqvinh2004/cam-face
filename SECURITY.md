# Security

cam-face unlocks a Mac by typing its login password when it recognizes a face. Know what that means before you
use it.

## What it does not protect against

- **It is not Face ID.** It uses an ordinary camera image: no depth or infrared sensor, no Secure Enclave
  matching. A match needs the same face on 3 frames plus a blink or a small head turn whose landmarks move like a 3D face rather than a flat picture, and glare or a tinted
  reflection on the face, or a phone or tablet outline around it, fails the scan. That stops a still photo and an obvious screen held
  up, but **a video of you (for example on a screen too close to show its edges) or a good mask can pass.** On public LFW photos (one image
  against one), no stranger in the 6,000 standard pairs reached the 0.45 match threshold, and over 16.5 million pairs
  of different names only twins, sisters, label errors and one unclear pair did ([MODEL.md](apps/CamFace/model/MODEL.md#measured-on-lfw)).
  That is not a false-accept rate for your camera and room. **A twin or a close relative may pass.**
- **The password is typed as synthetic key events.** They are sent to this session's `loginwindow` (the Lock
  Screen) rather than to whatever has keyboard focus, so a key that arrives after the Mac unlocks has no text
  field to land in. Before each key, cam-face checks that the same session is still locked. macOS has no API
  that binds the events to one lock or one session; the lock checks use undocumented session flags.
- The password and the face samples sit in your login Keychain, so anyone who can unlock that Keychain can read
  them. Copies of the password in memory are not zeroized.
- The Lock Screen badge and the lock checks use undocumented macOS interfaces, which may change.

Use it only on your own Mac, as your own account, where these risks are acceptable to you. Do not use it on
shared or managed Macs, or to protect anything that matters more than your convenience.

## Safeguards

- Face unlock pauses until you unlock once with your password: after 3 failed scans in a row, after a restart,
  and when the typed password did not unlock the Mac.
- Only the `CamFaceVault` helper reads the Keychain items, and it serves only a process that matches cam-face's
  code signature.
- Updates and the face model are installed only after their SHA-256 (and, for the app, its signing certificate,
  bundle identifier and version) are checked.
- The scan uses the Mac's own camera (or else a USB camera or Continuity Camera), never a virtual camera that
  could play a video into it.
- No images are stored. The log holds events, counts and scores only.

## Reporting a vulnerability

Please report it privately with GitHub's **Report a vulnerability** (Security tab of this repository), not in a
public issue. Include the macOS version, the cam-face version and the steps to reproduce. Never include your
password, Keychain contents or images of a face.
