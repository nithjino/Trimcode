/// Defensive parsers for FFmpeg's human-readable listings (`-encoders`, `-muxers`, `-filters`,
/// and the decoder and demuxer layouts they share) and encoder help (`-h encoder=…`), which
/// the profile tests check against fixtures (decision D23).
///
/// A parse failure is reported as an error ("capabilities unavailable"), never as an empty,
/// successful inventory (specification section 8.2). Layouts differ across FFmpeg versions,
/// so rows are located after the legend block instead of by fixed line numbers.
public enum CapabilityParseError: Error, Sendable, Hashable {
    case missingHeader(expected: String)
    case noEntries(listing: String)
    case tooManyUnparsedRows(listing: String, parsed: Int, unparsed: Int)
}

public enum CapabilityListParser {
    /// `-encoders` / `-decoders`: ` V....D name   description (codec xyz)`.
    public static func parseCodecs(_ output: String, header: String) throws -> [String: CapabilitySet.CodecEntry] {
        let rows = try rowLines(output, header: header)
        var entries: [String: CapabilitySet.CodecEntry] = [:]
        var unparsed = 0
        for line in rows {
            let fields = splitFields(line, count: 2)
            guard fields.count >= 2, fields[0].count == 6, let type = fields[0].first else {
                unparsed += 1
                continue
            }
            let mediaType: CapabilitySet.CodecEntry.MediaType = switch type {
            case "V": .video
            case "A": .audio
            case "S": .subtitle
            case "D": .data
            case "T": .attachment
            default: .unknown
            }
            let description = fields.count > 2 ? fields[2] : ""
            let flags = Array(fields[0])
            entries[fields[1]] = CapabilitySet.CodecEntry(
                name: fields[1],
                mediaType: mediaType,
                isExperimental: flags[3] == "X",
                codec: codecName(in: description) ?? fields[1],
                description: description
            )
        }
        try validate(listing: header, parsed: entries.count, unparsed: unparsed)
        return entries
    }

    /// `-muxers` / `-demuxers`. Flag columns contain spaces (`  E  mp4`), and the column width
    /// changed in FFmpeg 7 (`D.` → `D..`), so the width comes from the legend.
    public static func parseFormats(_ output: String, muxing: Bool) throws -> Set<String> {
        let listing = muxing ? "muxers" : "demuxers"
        let lines = normalizedLines(output)
        guard let headerIndex = lines.firstIndex(where: { $0 == "Formats:" || $0 == "File formats:" }) else {
            throw CapabilityParseError.missingHeader(expected: "Formats:")
        }
        let legend = lines[(headerIndex + 1)...].first(where: isLegendLine)
        let width = legend.map { $0.drop(while: { $0 == " " }).prefix(while: { $0 != " " }).count } ?? 2
        let rows = lines[(headerIndex + 1)...].filter { !isLegendLine($0) && !isSeparatorLine($0) && !$0.isEmpty }

        var names: Set<String> = []
        var unparsed = 0
        let flagIndex = muxing ? 1 : 0
        for line in rows {
            let characters = Array(line)
            guard characters.count > width + 2, characters[0] == " " else { unparsed += 1; continue }
            let flags = characters[1...width]
            let rest = String(characters[(width + 1)...]).trimmingSpaces()
            guard let name = rest.split(separator: " ", maxSplits: 1).first.map(String.init), !name.isEmpty else {
                unparsed += 1
                continue
            }
            let marker: Character = muxing ? "E" : "D"
            guard flags.allSatisfy({ " .DEd".contains($0) }) else { unparsed += 1; continue }
            if Array(flags)[flagIndex] == marker {
                // Demuxer rows list aliases: "matroska,webm".
                for alias in name.split(separator: ",") { names.insert(String(alias)) }
            }
        }
        try validate(listing: listing, parsed: names.count, unparsed: unparsed)
        return names
    }

    /// `-filters`: ` TS scale   V->V   description`. Older builds use three flag columns.
    public static func parseFilters(_ output: String) throws -> Set<String> {
        let rows = try rowLines(output, header: "Filters:")
        var names: Set<String> = []
        var unparsed = 0
        for line in rows {
            let fields = splitFields(line, count: 3)
            guard fields.count >= 3, (2...3).contains(fields[0].count),
                  fields[0].allSatisfy({ ".TSC".contains($0) }), fields[2].contains("->") else {
                unparsed += 1
                continue
            }
            names.insert(fields[1])
        }
        try validate(listing: "filters", parsed: names.count, unparsed: unparsed)
        return names
    }

    // MARK: Helpers

    static func normalizedLines(_ output: String) -> [String] {
        output.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map(String.init)
    }

    static func isLegendLine(_ line: String) -> Bool {
        let trimmed = line.trimmingSpaces()
        guard let range = trimmed.firstRange(of: " = ") else { return false }
        return !trimmed[..<range.lowerBound].contains(" ")
    }

    static func isSeparatorLine(_ line: String) -> Bool {
        let trimmed = line.trimmingSpaces()
        return trimmed.count >= 2 && trimmed.allSatisfy { $0 == "-" }
    }

    /// Lines after the header and its legend/separator block.
    static func rowLines(_ output: String, header: String) throws -> [String] {
        let lines = normalizedLines(output)
        guard let headerIndex = lines.firstIndex(where: { $0.trimmingSpaces() == header }) else {
            throw CapabilityParseError.missingHeader(expected: header)
        }
        return lines[(headerIndex + 1)...].filter { !isLegendLine($0) && !isSeparatorLine($0) && !$0.trimmingSpaces().isEmpty }
    }

    /// Splits off the first `count` whitespace-separated fields; the remainder (trimmed) follows.
    static func splitFields(_ line: String, count: Int) -> [String] {
        var fields: [String] = []
        var rest = Substring(line)
        for _ in 0..<count {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            guard !rest.isEmpty else { break }
            let field = rest.prefix(while: { $0 != " " && $0 != "\t" })
            fields.append(String(field))
            rest = rest.dropFirst(field.count)
        }
        let remainder = String(rest).trimmingSpaces()
        if !remainder.isEmpty { fields.append(remainder) }
        return fields
    }

    static func codecName(in description: String) -> String? {
        guard let start = description.ranges(of: "(codec ").last else { return nil }
        let tail = description[start.upperBound...]
        guard let end = tail.firstIndex(of: ")") else { return nil }
        let name = String(tail[..<end])
        return name.isEmpty ? nil : name
    }

    static func validate(listing: String, parsed: Int, unparsed: Int) throws {
        guard parsed > 0 else { throw CapabilityParseError.noEntries(listing: listing) }
        // Tolerate a few unexpected rows (new annotations); reject output that is mostly unparseable.
        if unparsed > max(5, parsed / 4) {
            throw CapabilityParseError.tooManyUnparsedRows(listing: listing, parsed: parsed, unparsed: unparsed)
        }
    }
}

/// Parsed `-h encoder=<name>` output. Profile tests check options against FFmpeg help fixtures with it.
public struct EncoderHelp: Sendable, Hashable, Codable {
    public var name: String
    public var pixelFormats: [String]
    public var sampleFormats: [String]
    public var sampleRates: [Int]
    public var optionNames: Set<String>

    /// Returns `nil` when FFmpeg reports the encoder is not recognized (it exits 0 in that case).
    public static func parse(_ output: String, encoder: String) -> EncoderHelp? {
        let lines = CapabilityListParser.normalizedLines(output)
        guard lines.contains(where: { $0.hasPrefix("Encoder \(encoder) [") }) else { return nil }
        func values(_ label: String) -> [String] {
            guard let line = lines.first(where: { $0.trimmingSpaces().hasPrefix(label) }) else { return [] }
            return line.trimmingSpaces().dropFirst(label.count).split(separator: " ").map(String.init)
        }
        return EncoderHelp(
            name: encoder,
            pixelFormats: values("Supported pixel formats:"),
            sampleFormats: values("Supported sample formats:"),
            sampleRates: values("Supported sample rates:").compactMap { Int($0) },
            optionNames: optionNames(lines)
        )
    }

    /// Option rows are indented two spaces and start with "-name <type>"; enum value rows are
    /// indented further and are not options.
    static func optionNames(_ lines: [String]) -> Set<String> {
        var names: Set<String> = []
        for line in lines where line.hasPrefix("  -") {
            let fields = CapabilityListParser.splitFields(line, count: 2)
            guard fields.count >= 2, fields[1].hasPrefix("<") else { continue }
            names.insert(String(fields[0].dropFirst()))
        }
        return names
    }
}
