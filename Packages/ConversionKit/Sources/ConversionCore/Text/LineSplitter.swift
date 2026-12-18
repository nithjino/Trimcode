/// Incremental splitter for process output (specification section 8.3).
///
/// Accepts arbitrarily fragmented bytes, including UTF-8 sequences split across chunks.
/// LF, CR, and CRLF all end a line, and a CRLF split across chunks counts once. Lines longer
/// than `maximumLineLength` bytes are truncated and the remainder discarded up to the next
/// terminator. `finish()` returns a final unterminated line.
public struct LineSplitter: Sendable {
    public struct Line: Sendable, Hashable {
        public var text: String
        /// True when bytes were discarded because the line exceeded the length bound.
        public var truncated: Bool

        public init(text: String, truncated: Bool = false) {
            self.text = text
            self.truncated = truncated
        }
    }

    public let maximumLineLength: Int
    private var buffer: [UInt8] = []
    private var discarding = false
    private var previousWasCR = false

    public init(maximumLineLength: Int = 16 * 1024) {
        precondition(maximumLineLength > 0)
        self.maximumLineLength = maximumLineLength
    }

    public mutating func append(_ bytes: some Sequence<UInt8>) -> [Line] {
        var lines: [Line] = []
        for byte in bytes {
            if byte == 0x0A, previousWasCR {
                previousWasCR = false
                continue // LF completing a CRLF that already ended the line.
            }
            previousWasCR = byte == 0x0D
            if byte == 0x0A || byte == 0x0D {
                lines.append(takeLine())
                continue
            }
            if buffer.count < maximumLineLength {
                buffer.append(byte)
            } else {
                discarding = true
            }
        }
        return lines
    }

    /// Returns the final unterminated line, if any, and resets the splitter.
    public mutating func finish() -> [Line] {
        defer { previousWasCR = false }
        if buffer.isEmpty && !discarding { return [] }
        return [takeLine()]
    }

    private mutating func takeLine() -> Line {
        var bytes = buffer
        if discarding { bytes = Self.trimIncompleteUTF8Suffix(bytes) }
        let line = Line(text: String(decoding: bytes, as: UTF8.self), truncated: discarding)
        buffer.removeAll(keepingCapacity: true)
        discarding = false
        return line
    }

    /// Drops a trailing partial UTF-8 sequence created by truncation, so truncation never
    /// introduces a replacement character that was not in the source.
    static func trimIncompleteUTF8Suffix(_ bytes: [UInt8]) -> [UInt8] {
        var end = bytes.count
        var continuation = 0
        while end > 0, bytes[end - 1] & 0xC0 == 0x80, continuation < 3 {
            end -= 1
            continuation += 1
        }
        guard end > 0 else { return bytes }
        let lead = bytes[end - 1]
        let expected: Int = switch lead {
        case 0x00..<0x80: 0
        case 0xC0..<0xE0: 1
        case 0xE0..<0xF0: 2
        case 0xF0..<0xF8: 3
        default: continuation
        }
        if lead < 0x80 { return Array(bytes[..<(end + continuation)]) }
        return continuation == expected ? bytes : Array(bytes[..<(end - 1)])
    }
}
