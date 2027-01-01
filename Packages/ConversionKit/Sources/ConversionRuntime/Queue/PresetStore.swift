import ConversionCore
import Foundation

/// The person's own presets as schema-versioned JSON (specification section 9.3). An
/// unreadable or newer file is moved aside and reported, never overwritten.
public struct PresetStore: Sendable {
    public static let currentSchemaVersion = 1
    public let file: URL

    public init(directory: URL) {
        file = directory.appending(path: "Presets.json")
    }

    struct Stored: Codable {
        var schemaVersion: Int
        var presets: [Preset]
    }

    public func load() -> (presets: [Preset], note: RecoveryNote?) {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return ([], nil)
        } catch {
            data = Data() // Not readable now: moved aside below like a damaged file.
        }
        guard let stored = try? VersionedJSON.decode(Stored.self, from: data, current: Self.currentSchemaVersion).get() else {
            let target = file.deletingLastPathComponent().appending(path: "Presets-unreadable-\(UUID().uuidString.prefix(8)).json")
            let moved = (try? FileManager.default.moveItem(at: file, to: target)) != nil
            return ([], RecoveryNote("Your saved presets could not be read.",
                                     detail: moved ? "The file was kept at \(target.path(percentEncoded: false))." : nil))
        }
        // Built-in IDs are reserved; a custom preset never shadows one.
        return (stored.presets.filter { !$0.isBuiltIn }, nil)
    }

    public func save(_ presets: [Preset]) throws {
        try VersionedJSON.write(Stored(schemaVersion: Self.currentSchemaVersion, presets: presets.filter { !$0.isBuiltIn }),
                                to: file, pretty: true)
    }
}
