/// A stable, user-explainable finding (specification section 7.2): code, severity, the field it
/// concerns, plain-language message, and a recovery action. Errors block export; warnings and
/// information are shown before queuing.
public struct ValidationIssue: Sendable, Hashable, Codable, Identifiable {
    public enum Severity: String, Sendable, Hashable, Codable, Comparable {
        case info, warning, error

        public static func < (lhs: Self, rhs: Self) -> Bool {
            let order: [Severity] = [.info, .warning, .error]
            return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
        }
    }

    /// Stable identifiers; persisted and used by tests. Never renumber or reuse.
    public enum Code: String, Sendable, Hashable, Codable {
        // Inspection
        case noStreams
        case noVideoStream
        case durationUnknown
        case frameRateUnverified
        case hdrUnsupported
        case hdrSource
        case hdrUntagged
        case hdrColorAssumed
        case dynamicMetadataDropped
        case alphaUnsupported
        case orientationUnsupported
        case interlacedSource
        case bitmapSubtitlesPresent
        case attachedPictureIgnored
        // Planning
        case toolsUnavailable
        case capabilitiesUnconfirmed
        case encoderUnavailable
        case muxerUnavailable
        case videoStreamInvalid
        case audioStreamInvalid
        case audioStreamUnsupported
        case dimensionsRounded
        case squarePixelsApplied
        case orientationApplied
        case audioDownmixed
        case streamsOmitted
        case outputNameInvalid
        case outputExtensionAdjusted
        case profileUnknown
        case combinationUnsupported
        case rateControlInvalid
        // Editing (M5)
        case trimInvalid
        case trimUnverified
        case cropInvalid
        case sizeInvalid
        // Advanced encoding (M7)
        case hardwareUnchecked
        case hardwareUnusable
        case targetSizeInvalid
        case copyUnsupported
        case twoPassPlanned
        // Advanced editing (M8)
        case timelineInvalid
        case segmentsJoined
        case audioLeftOut
        case replacementAudioPlanned
        case reverseTooLong
        case fadeInvalid
        case rangeConversionInvalid
        case filterUnavailable
        // Subtitles, captions, overlays (M9)
        case overlayInvalid
        case subtitleInvalid
        case subtitleStylingLost
        case softSubtitlesNeedUnchangedTiming
        case libassMissing
        case frameRateInvalid
        case frameRateConverted
        // Execution boundary (runtime)
        case sourceChanged
        case toolsChanged
    }

    public var code: Code
    public var severity: Severity
    /// Dotted path of the concerned field, e.g. `source.video`, `output.fileName`.
    public var field: String
    public var message: String
    public var recovery: String?

    public init(_ code: Code, _ severity: Severity, field: String, message: String, recovery: String? = nil) {
        self.code = code
        self.severity = severity
        self.field = field
        self.message = message
        self.recovery = recovery
    }

    public var id: String { "\(code.rawValue)@\(field)" }
    public var blocksExport: Bool { severity == .error }
}

extension Array where Element == ValidationIssue {
    public var blocking: [ValidationIssue] { filter(\.blocksExport) }
    public var hasBlockingIssue: Bool { contains(where: \.blocksExport) }
    public func contains(_ code: ValidationIssue.Code) -> Bool { contains(where: { $0.code == code }) }

    /// Appends an issue that blocks export.
    mutating func block(_ code: ValidationIssue.Code, _ field: String, _ message: String, _ recovery: String? = nil) {
        append(ValidationIssue(code, .error, field: field, message: message, recovery: recovery))
    }

    /// Appends an issue that informs or warns without blocking.
    mutating func note(_ code: ValidationIssue.Code, _ field: String, _ message: String, severity: ValidationIssue.Severity = .info) {
        append(ValidationIssue(code, severity, field: field, message: message))
    }
}
