# Security

cam-face unlocks a Mac by typing its login password when it recognizes a face. Know what that means before you
use it.

## What it does not protect against

- **It is not Face ID.** It uses an ordinary camera image: no depth or infrared sensor, no Secure Enclave
  matching. A match needs the same face on 3 frames plus a blink or a small head turn. That stops a still
  photo, but **a video of you or a good mask can pass.** No false-accept rate has been measured, and the
  thresholds are not calibrated on many people. Someone who looks like you may pass.
- **The password is typed with keyboard events**, which go to whatever has keyboard focus. Before each key,
  cam-face checks that the same session is still locked and that Secure Input is on (the Lock Screen turns it
  on while its password field has focus). That narrows the window to about one key, but does not close it, and
  Secure Input is a system-wide flag that any app can turn on.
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
- No images are stored. The log holds events, counts and scores only.

## Reporting a vulnerability

Please report it privately with GitHub's **Report a vulnerability** (Security tab of this repository), not in a
public issue. Include the macOS version, the cam-face version and the steps to reproduce. Never include your
password, Keychain contents or images of a face.
