/// Transport DTOs for `ffprobe -show_format -show_streams -show_chapters -of json`
/// (specification section 6.1). Every field is optional and decoded leniently: an unknown
/// field is ignored, and a field with an unexpected type becomes `nil` instead of failing the
/// whole document. Normalization into domain values happens in `ProbeNormalizer`.
public struct ProbeDocument: Decodable, Sendable {
    public var format: Format?
    public var streams: [Stream]
    public var chapters: [Chapter]

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        format = c.lenient(Format.self, "format")
        streams = c.lenient([Lenient<Stream>].self, "streams")?.compactMap(\.value) ?? []
        chapters = c.lenient([Lenient<Chapter>].self, "chapters")?.compactMap(\.value) ?? []
    }

    public struct Format: Decodable, Sendable {
        public var formatName: String?
        public var duration: String?
        public var startTime: String?
        public var bitRate: String?
        public var tags: [String: String]

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            formatName = c.text("format_name")
            duration = c.text("duration")
            startTime = c.text("start_time")
            bitRate = c.text("bit_rate")
            tags = c.tags()
        }
    }

    public struct Stream: Decodable, Sendable {
        public var index: Int?
        public var codecType: String?
        public var codecName: String?
        public var profile: String?
        public var width: Int?
        public var height: Int?
        public var sampleAspectRatio: String?
        public var pixelFormat: String?
        public var bitsPerRawSample: String?
        public var realFrameRate: String?
        public var averageFrameRate: String?
        public var timeBase: String?
        public var startTime: String?
        public var duration: String?
        public var frameCount: String?
        public var colorRange: String?
        public var colorSpace: String?
        public var colorTransfer: String?
        public var colorPrimaries: String?
        public var fieldOrder: String?
        public var channels: Int?
        public var channelLayout: String?
        public var sampleRate: String?
        public var sampleFormat: String?
        public var bitRate: String?
        public var disposition: [String: Int]
        public var tags: [String: String]
        public var sideData: [SideData]

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            index = c.integer("index")
            codecType = c.text("codec_type")
            codecName = c.text("codec_name")
            profile = c.text("profile")
            width = c.integer("width")
            height = c.integer("height")
            sampleAspectRatio = c.text("sample_aspect_ratio")
            pixelFormat = c.text("pix_fmt")
            bitsPerRawSample = c.text("bits_per_raw_sample")
            realFrameRate = c.text("r_frame_rate")
            averageFrameRate = c.text("avg_frame_rate")
            timeBase = c.text("time_base")
            startTime = c.text("start_time")
            duration = c.text("duration")
            frameCount = c.text("nb_frames")
            colorRange = c.text("color_range")
            colorSpace = c.text("color_space")
            colorTransfer = c.text("color_transfer")
            colorPrimaries = c.text("color_primaries")
            fieldOrder = c.text("field_order")
            channels = c.integer("channels")
            channelLayout = c.text("channel_layout")
            sampleRate = c.text("sample_rate")
            sampleFormat = c.text("sample_fmt")
            bitRate = c.text("bit_rate")
            disposition = (c.lenient([String: Lenient<Int>].self, "disposition") ?? [:]).compactMapValues(\.value)
            tags = c.tags()
            sideData = c.lenient([Lenient<SideData>].self, "side_data_list")?.compactMap(\.value) ?? []
        }
    }

    public struct SideData: Decodable, Sendable {
        public var type: String?
        public var displayMatrix: String?
        /// Counter-clockwise degrees, as FFprobe reports it.
        public var rotation: Double?
        public var dolbyVisionProfile: Int?
        public var dolbyVisionCompatibilityID: Int?

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            type = c.text("side_data_type")
            displayMatrix = c.text("displaymatrix")
            rotation = c.number("rotation")
            dolbyVisionProfile = c.integer("dv_profile")
            dolbyVisionCompatibilityID = c.integer("dv_bl_signal_compatibility_id")
        }
    }

    public struct Chapter: Decodable, Sendable {
        public var startTime: String?
        public var endTime: String?
        public var tags: [String: String]

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: AnyKey.self)
            startTime = c.text("start_time")
            endTime = c.text("end_time")
            tags = c.tags()
        }
    }
}

// MARK: Lenient decoding

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

/// Wraps a value whose decoding failure should drop only that element.
struct Lenient<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
}

extension KeyedDecodingContainer where Key == AnyKey {
    func lenient<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        (try? decodeIfPresent(type, forKey: AnyKey(stringValue: key))) ?? nil
    }

    /// Strings, or numbers rendered as strings (FFprobe is not consistent across fields).
    func text(_ key: String) -> String? {
        if let string = lenient(String.self, key) { return string }
        if let int = lenient(Int64.self, key) { return String(int) }
        if let double = lenient(Double.self, key) { return String(double) }
        return nil
    }

    func integer(_ key: String) -> Int? {
        if let int = lenient(Int.self, key) { return int }
        return lenient(String.self, key).flatMap { Int($0) }
    }

    func number(_ key: String) -> Double? {
        if let double = lenient(Double.self, key) { return double }
        return lenient(String.self, key).flatMap { Double($0) }
    }

    func tags() -> [String: String] {
        (lenient([String: Lenient<String>].self, "tags") ?? [:]).compactMapValues(\.value)
    }
}
