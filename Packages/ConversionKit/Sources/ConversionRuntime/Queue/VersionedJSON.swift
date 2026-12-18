import Foundation

/// Mechanics shared by the schema-versioned JSON stores (queue, attempt journals, presets, tool
/// preference; specification section 7.2). Each store keeps its own policy for a value it can't
/// use: a quarantine folder, a copy set aside with a reason, or a reported issue.
enum VersionedJSON {
    enum Problem: Error, Equatable {
        /// Not JSON, no version, or not the expected shape.
        case unreadable
        /// Written by a newer VideoConverter.
        case newer(Int)
        /// Older than any version this one can migrate.
        case older(Int)
    }

    /// Reads the schema version first, then decodes `type` only when the version is supported.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, current: Int, oldest: Int = .min) -> Result<T, Problem> {
        guard let version = try? JSONDecoder().decode(SchemaVersion.self, from: data) else { return .failure(.unreadable) }
        if version.schemaVersion > current { return .failure(.newer(version.schemaVersion)) }
        if version.schemaVersion < oldest { return .failure(.older(version.schemaVersion)) }
        guard let value = try? JSONDecoder().decode(type, from: data) else { return .failure(.unreadable) }
        return .success(value)
    }

    /// Creates the containing folder, then writes `value` atomically with sorted keys.
    static func write<T: Encodable>(_ value: T, to file: URL, pretty: Bool = false) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
    }
}

struct SchemaVersion: Decodable {
    var schemaVersion: Int
}
