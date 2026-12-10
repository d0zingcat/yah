import CryptoKit
import Foundation

enum RimeDictionary {
    private struct Manifest: Decodable {
        struct File: Decodable {
            let path: String
            let size: Int
            let sha256: String
        }

        let revision: String
        let files: [File]
    }

    private static let bundled: URL? = {
        if let data = Bundle.main.url(forResource: "RimeData", withExtension: nil) { return data }
        #if os(iOS)
        if let keyboard = Bundle.main.builtInPlugInsURL?.appendingPathComponent("Keyboard.appex") {
            return Bundle(url: keyboard)?.url(forResource: "RimeData", withExtension: nil)
        }
        #endif
        return nil
    }()

    private static let manifest: Manifest? = {
        guard let url = bundled?.appendingPathComponent("download.json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }()

    private static func destination() throws -> URL {
        guard let manifest else { throw CocoaError(.fileReadCorruptFile) }
        #if os(iOS)
        let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.local.yah.voice")
        #else
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        #endif
        guard let root else { throw CocoaError(.fileWriteNoPermission) }
        return root.appendingPathComponent("YaH/RimeDictionaries").appendingPathComponent(manifest.revision)
    }

    static func installed() -> URL? {
        // Also supports the full source tree used by the standalone composition tests.
        let directory = [try? destination(), bundled].compactMap { $0 }.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("build/rime_ice.table.bin").path)
        }
        return directory
    }

    static func install() async throws {
        guard installed() == nil else { return }
        guard let bundled, let manifest else { throw CocoaError(.fileReadCorruptFile) }
        let target = try destination()
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = open(parent.appendingPathComponent(".install.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
        guard installed() == nil else { return }

        let stage = parent.appendingPathComponent(".download")
        if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
        defer { try? fm.removeItem(at: stage) }
        try fm.copyItem(at: bundled, to: stage)
        #if os(iOS)
        var backupURL = stage
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try backupURL.setResourceValues(resourceValues)
        #endif

        let base = URL(string: "https://raw.githubusercontent.com/d0zingcat/yah/")!
            .appendingPathComponent(manifest.revision).appendingPathComponent("Shared/RimeData")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        for file in manifest.files {
            let (download, response) = try await session.download(from: base.appendingPathComponent(file.path))
            defer { try? fm.removeItem(at: download) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let content = try Data(contentsOf: download, options: .mappedIfSafe)
            let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
            guard content.count == file.size, digest == file.sha256 else { throw CocoaError(.fileReadCorruptFile) }
            let output = stage.appendingPathComponent(file.path)
            try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: download, to: output)
        }
        try fm.moveItem(at: stage, to: target)
    }
}
