import CamKit
import Foundation

/// cam-face's text in the current language (CamKit's one switch). Keys are the English text; Vietnamese values are in
/// Resources/Localizable.xcstrings.
func tr(_ key: String) -> String { CamLanguage.text(key, bundle: .module) }

/// Text with placeholders (`%@`, `%lld`) filled in the current language's order.
func trf(_ key: String, _ arguments: CVarArg...) -> String { String(format: tr(key), arguments: arguments) }

extension CamAppIdentity {
    static let camFace = CamAppIdentity(name: "cam-face", bundleName: "CamFace.app", bundleIdentifier: "local.camface.app",
                                        repository: "vdqvinh2004/cam-face", assetPrefix: "CamFace", folderName: "cam-face")
}
