import ConversionCore
import ConversionRuntime

/// Sentences both apps show, so a correction reaches both. Labels stay in the views: Mac and GNOME
/// write them differently.
enum Wording {
    // MARK: Settings panel

    static let customSettings = "Custom settings. Save as a preset to reuse them."
    static let presetContents = "Saves this video's format, codecs, and quality. Tracks, edits, and the destination are not part of a preset."
    static let presetReplaced = "A preset with this name exists and will be replaced."
    static let copiedVideo = "The video is kept exactly as it is: faster and lossless, but trimming, cropping, resizing, rotating, and frame rate changes aren't available."
    static let findQuality = "Find Smallest Size That Looks the Same"
    static let speed = "Slower encoding usually gives a smaller file at the same quality."
    static let formatLosesHDR = "This format can't store HDR. Choose MP4, MOV, MKV, or WebM, or Convert to SDR."
    static let frameRate = "Same as Source keeps the original frame timing. A constant rate repeats or drops frames as needed."

    // MARK: Edits

    static let suggestedCuts = "Finds silent parts, black parts, and scene changes, so you can leave parts out without searching for them. Nothing changes until you apply it."
    static let replacesCuts = "Replaces the current trim and segments."
    static let reversedWithoutAudio = "Otherwise the reversed video has no audio."
    static let isProgressive = "This video is progressive; deinterlacing isn't needed."
    static let deinterlace = "Removes interlacing combs from video recorded in fields."
    static let replacementAudio = "Use the audio from another file instead of this video's audio."
    static let burnedIn = "Drawn into the picture at the source's times, so they follow trims, segments, and speed."
    static let subtitleTrack = "A track viewers can turn on or off. Needs the video's timing unchanged."
    static let spokenLanguage = "Choosing the language is more reliable than detecting it, above all for short sentences."
    static let blur = "Blur a rectangle, such as a license plate or a face"
    static let keyLimit = "Up to \(LayerKey.limit) position keys. Remove a key before adding another."

    // MARK: Conversions

    static let renamed = "Another file already had the planned name, so this one was saved under a new name."
    static let finishedBeforeCancel = "The conversion had already finished when it was canceled, so the file was kept."
    static let nothingSaved = "No output was saved. Your source video was not changed."
    static let resultHeld = "The larger file is kept privately until you decide. Your source video was not changed."
    static let canceled = "The conversion was canceled and its unfinished file was removed."
    static let interrupted = "Conversion was interrupted. Restart from the beginning."
    static let retryKeepsFiles = "Starts again in a new folder; the earlier files are not touched."
    static let maybeStillRunning = "Trimcode stopped while converting, and its FFmpeg process may still be running."
    static let finishedBeforeStop = "The conversion had finished before Trimcode stopped."
    static let keepOrRemove = "Keep it after a final check, or remove this entry; the file itself is never deleted."
    static let copyDetails = "Copy the problem, its details, and the FFmpeg command for troubleshooting"
    static let frozenSettings = "These settings were frozen when the conversion was added. Changing the video's settings now makes a new conversion."
    static let recovery = "Files that were not certainly created by Trimcode are never deleted."
    static let batchReady = "All are ready. Each is converted with its own settings."
    static let pasteSettings = "Apply the copied format, quality, and edits. Trims, subtitles, and file names stay as they are."

    // MARK: Tools, storage, and logs

    static let chosenTools = "Trimcode keeps using the programs you chose and does not switch to another installation on its own."
    static let tools = "Trimcode uses FFmpeg and FFprobe that you install and maintain. It never downloads, installs, or modifies them."
    static let toolChoiceUnreadable = "Your saved tool choice could not be read, so tools were found automatically."
    static let toolChoiceNewer = "Your saved tool choice came from a newer version of Trimcode, so tools were found automatically."
    static let capabilities = "Listed means this FFmpeg build includes the component. Each preset still checks that its conversion works before it is offered."
    static let newConversions = "Applies to videos you add from now on. Videos already in the list keep their settings."
    static let previewCache = "Still frames and short samples made for previews. The oldest are removed automatically when the cache is full. The preview currently shown is kept."
    static let speechModel = "OpenAI's Whisper large-v3-turbo and Silero voice detection (both MIT licensed), downloaded from \(SpeechModelFile.host). The download is the only time this feature uses the internet."
    static let clearLog = "Remove every entry. Clear before repeating an action to gather only its log."
    static let saveLog = "Save the entries shown as a text file"
    static let changeLogFilter = "Change the filter to see more entries."

    // MARK: With a value

    static func changed(from preset: Preset) -> String { "Changed from \(preset.name). Save as a preset to reuse these settings." }
    static func layerPixels(_ edits: CompiledEdits) -> String {
        "Pixels from the top-left of the \(edits.width) × \(edits.height) output. In the Edited view, drag a box to move it or a corner to resize it."
    }
    static func replacedFonts(_ missing: [String]) -> String { "These fonts aren't installed and will be replaced: \(missing.joined(separator: ", "))." }
    static func bitmapSubtitles(_ count: Int) -> String {
        "\(count == 1 ? "One picture-based subtitle track" : "\(count) picture-based subtitle tracks") can't be converted or burned in by this version."
    }
    static func paused(position: Int) -> String { "The queue is paused. This conversion is number \(position) in line." }
    static func waiting(position: Int) -> String { "Waiting for earlier conversions to finish (number \(position) in line)." }
    static func exceeds(target bytes: Int64) -> String { "Saved at your request although it is larger than the \(TargetSizeBudget.describe(bytes)) target." }
    static func retrySmaller(than held: HeldOutput) -> String {
        "Converts again at a lower bitrate based on the \(TargetSizeBudget.describe(held.bytes)) result, and deletes that result"
    }
    static let speechOffline = "Runs offline on this \(PlatformText.computer). Saves a new .srt file in the destination folder."
    static let speechIsOff = "Subtitles can also be created from speech, offline on this \(PlatformText.computer). Turn it on in Settings › Subtitles."

    static func length(_ policy: AudioDurationPolicy) -> String {
        switch policy {
        case .fitToVideo: "The video's length: longer audio is cut, shorter audio ends in silence."
        case .loopVideo: "The audio's length: the edited video repeats until the audio ends."
        case .keepAudioLength: "The audio's length: the last frame is held if the audio is longer, the video is cut if it is shorter."
        }
    }
}
