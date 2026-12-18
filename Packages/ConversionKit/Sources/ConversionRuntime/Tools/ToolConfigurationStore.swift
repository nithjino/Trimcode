import Foundation

/// Persisted tool preference: automatic discovery or an explicit pair.
public struct ToolConfiguration: Sendable, Hashable, Codable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var explicitSelection: ToolSelection?

    public init(explicitSelection: ToolSelection? = nil) {
        schemaVersion = Self.currentSchemaVersion
        self.explicitSelection = explicitSelection
    }
}

/// Versioned JSON in UserDefaults (simple preference; specification section 2 "Storage").
/// An unreadable or newer-schema value is reported, not silently replaced, and automatic
/// discovery is used until the person chooses again.
public struct ToolConfigurationStore: Sendable {
    public enum LoadIssue: Sendable, Hashable {
        case unreadable(String)
        case unsupportedSchema(Int)
    }

    public let suiteName: String?
    public static let key = "ToolConfiguration"

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    public func load() -> (configuration: ToolConfiguration, issue: LoadIssue?) {
        let defaults = defaults
        if let data = defaults.data(forKey: Self.key) {
            switch VersionedJSON.decode(ToolConfiguration.self, from: data, current: ToolConfiguration.currentSchemaVersion) {
            case .success(let configuration):
                return (configuration, nil)
            case .failure(.newer(let version)), .failure(.older(let version)):
                return (ToolConfiguration(), .unsupportedSchema(version))
            case .failure(.unreadable):
                return (ToolConfiguration(), .unreadable("The saved tool preference could not be read."))
            }
        }
        return (ToolConfiguration(), nil)
    }

    public func save(_ configuration: ToolConfiguration) {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
