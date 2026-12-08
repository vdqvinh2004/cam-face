import CamKit
import Foundation

/// Where the face model comes from. Builds from source carry it in the app (build.sh). Releases do not: the model is a
/// separate release asset (CC BY-SA 4.0, see model/MODEL.md), so it can be withdrawn without touching the app. Either
/// way only the pinned files below are ever loaded.
enum ModelStore {
    static let name = "facelivtv2-s-fp32.mlmodelc"
    /// The release asset. Its tag never changes while the model is the same.
    static let download = URL(string: "https://github.com/\(CamAppIdentity.camFace.repository)/releases/download/model-1/\(name).zip")!
    /// SHA-256 of each file, the same list build.sh checks.
    static let files: [String: String] = [
        "model.mil": "34ce571f55acb52339e643590de95febf6a1c2dacaad5d3d914ffff5ae74a28a",
        "coremldata.bin": "fd6f920585c97d9465e4926f08e54fc764a0616e3350b61ab87ec4c418a34c9e",
        "weights/weight.bin": "1af697c914162e68e907b6bbf40e80ed5c15cfafe7d92decf63acc6fc17060eb",
        "analytics/coremldata.bin": "c49efc5f6608106aadd8ec7bc8c73904091cfbeef6e2cee197bdc0396ddb3223",
    ]

    static var bundled: URL? { Bundle.main.url(forResource: "facelivtv2-s-fp32", withExtension: "mlmodelc") }
    static var installed: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/cam-face/Model/\(name)", isDirectory: true)
    }

    /// The model to load: the app's own copy (sealed by its signature), else the installed copy if its files match.
    static func current() -> URL? {
        if let bundled { return bundled }
        return verify(installed) ? installed : nil
    }

    /// True when the folder holds exactly the pinned files.
    static func verify(_ folder: URL) -> Bool {
        files.allSatisfy { UpdatePackage.digest(of: folder.appendingPathComponent($0.key)) == $0.value }
    }

    enum Failure: String, Error { case download = "modelDownloadFailed", unpack = "modelUnpackFailed", mismatch = "modelMismatch" }

    /// A build that carries the model also installs it, so a later release (which does not) keeps working.
    static func adoptBundled() {
        guard let bundled, !verify(installed) else { return }
        try? place(bundled, copy: true)
    }

    /// Downloads the release asset, checks every file and installs it.
    static func downloadAndInstall() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 60
        guard let (data, response) = try? await URLSession(configuration: configuration).data(from: download),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 40_000_000 else { throw Failure.download }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("cam-face-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("model.zip")
        try data.write(to: zip)
        try install(from: zip)
    }

    /// Installs a model the owner chose: the release zip, or a `.mlmodelc` folder.
    static func install(from source: URL) throws {
        if source.hasDirectoryPath || source.pathExtension == "mlmodelc" {
            guard verify(source) else { throw Failure.mismatch }
            try place(source, copy: true); return
        }
        let unpacked = FileManager.default.temporaryDirectory.appendingPathComponent("cam-face-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: unpacked) }
        let ditto = CamProcessRunner().run("/usr/bin/ditto", ["-x", "-k", source.path, unpacked.path])
        let folder = unpacked.appendingPathComponent(name)
        guard ditto.status == 0 else { throw Failure.unpack }
        guard verify(folder) else { throw Failure.mismatch }
        try place(folder, copy: false)
    }

    private static func place(_ folder: URL, copy: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: installed)
        if copy { try fm.copyItem(at: folder, to: installed) } else { try fm.moveItem(at: folder, to: installed) }
        guard verify(installed) else { try? fm.removeItem(at: installed); throw Failure.mismatch }
    }
}
