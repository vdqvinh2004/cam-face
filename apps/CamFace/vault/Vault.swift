import Darwin
import Foundation
import LocalAuthentication
import Security

// CamFaceVault: the only code that touches cam-face's Keychain items.
// The signing certificate has no Team ID, so the login keychain grants access by cdhash and asked again
// after every app rebuild. This helper is built once and copied unchanged into each app build, so its
// cdhash and the owner's "Always Allow" stay valid. It serves only a parent process that is cam-face
// signed with the owner's certificate.
//
// Usage: CamFaceVault exists|read|read-quiet|save|delete <account>
// read/read-quiet write the item to stdout; save takes it on stdin. The OSStatus goes to stderr.

let service = "local.camface.app"
let labels = ["login-password": "cam-face: mật khẩu đăng nhập", "face-gallery": "cam-face: mẫu khuôn mặt"]
// Same designated requirement the app is signed with (apps/CamFace/build.sh).
let callerRequirement = #"identifier "local.camface.app" and certificate leaf = H"f13e5527f7f83774c9ab9f60534dbef7f2a2892b""#

func finish(_ status: OSStatus, _ output: Data? = nil) -> Never {
    if let output { FileHandle.standardOutput.write(output) }
    FileHandle.standardError.write(Data("\(status)\n".utf8))
    exit(status == errSecSuccess ? 0 : 1)
}

// shortcut: the parent is identified by PID (no audit token for a parent); a PID reused between spawn
// and check is not handled. Upgrade to an XPC service with audit-token checks if this ever ships.
func callerTrusted() -> Bool {
    var code: SecCode?, requirement: SecRequirement?
    let attributes = [kSecGuestAttributePid: NSNumber(value: getppid())] as CFDictionary
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(callerRequirement as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}

/// The login keychain is a file keychain: LAContext alone does not stop its access dialog, so the
/// process-wide UI switch (deprecated, looked up at run time) is turned off for Lock Screen reads.
func withoutKeychainUI(_ body: () -> OSStatus) -> OSStatus {
    typealias SetAllowed = @convention(c) (UInt8) -> OSStatus
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainSetUserInteractionAllowed") else { return body() }
    let set = unsafeBitCast(symbol, to: SetAllowed.self)
    _ = set(0)
    defer { _ = set(1) }
    return body()
}

let arguments = CommandLine.arguments
guard arguments.count == 3, let label = labels[arguments[2]] else { finish(errSecParam) }
guard callerTrusted() else {
    FileHandle.standardError.write(Data("caller_untrusted\n".utf8))
    finish(errSecAuthFailed)
}
let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: arguments[2]]

switch arguments[1] {
case "exists":
    var query = base
    query[kSecMatchLimit] = kSecMatchLimitOne
    query[kSecReturnAttributes] = true
    finish(SecItemCopyMatching(query as CFDictionary, nil))
case "read", "read-quiet":
    var query = base, result: CFTypeRef?
    query[kSecMatchLimit] = kSecMatchLimitOne
    query[kSecReturnData] = true
    let quiet = arguments[1] == "read-quiet"
    if quiet {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext] = context
    }
    let status = quiet ? withoutKeychainUI { SecItemCopyMatching(query as CFDictionary, &result) }
        : SecItemCopyMatching(query as CFDictionary, &result)
    finish(status, status == errSecSuccess ? result as? Data : nil)
case "save":
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty, data.count <= 1 << 20 else { finish(errSecParam) }
    // Never delete the old item or its ACL just to replace the value.
    let changes: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: label]
    let status = SecItemUpdate(base as CFDictionary, changes as CFDictionary)
    guard status == errSecItemNotFound else { finish(status) }
    finish(SecItemAdd(base.merging(changes) { _, new in new } as CFDictionary, nil))
case "delete":
    let status = SecItemDelete(base as CFDictionary)
    finish(status == errSecItemNotFound ? errSecSuccess : status)
default:
    finish(errSecParam)
}
