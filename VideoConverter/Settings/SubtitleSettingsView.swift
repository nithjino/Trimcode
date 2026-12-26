import ConversionCore
import ConversionRuntime
import SwiftUI

/// Settings › Subtitles (D56): turning automatic subtitles on, with what is downloaded, where it
/// is kept, and what stays on this Mac said before anything is downloaded.
struct SubtitleSettingsView: View {
    let model: AppModel
    @State private var confirming = false

    private var size: String { Format.bytes(SpeechModelFile.totalBytes) }
    private var folder: String { (model.speechModels.directory.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath }

    var body: some View {
        let preferences = model.preferences
        Form {
            Section {
                Toggle("Create subtitles from speech", isOn: Binding(
                    get: { preferences.automaticSubtitles },
                    set: { on in
                        if on, model.speechModel != .installed { confirming = true } else { preferences.automaticSubtitles = on }
                        if !on { model.cancelSpeechDownload() }
                    }
                ))
                .accessibilityIdentifier("automaticSubtitlesToggle")
            } footer: {
                Text("Adds “Create Subtitles from Speech” to the inspector's Subtitles section. It works offline: your Mac does the listening, and your videos, audio, and subtitles are never sent anywhere.")
            }
            if preferences.automaticSubtitles || model.speechModel != .missing {
                Section {
                    status
                    LabeledContent("Kept in") {
                        Text(folder).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            .accessibilityIdentifier("speechModelFolder")
                    }
                } header: {
                    Text("Speech Model")
                } footer: {
                    Text("OpenAI's Whisper large-v3-turbo and Silero voice detection (both MIT licensed), downloaded from \(SpeechModelFile.host). The download is the only time this feature uses the internet.")
                }
            }
        }
        .formStyle(.grouped)
        .alert("Download the speech model?", isPresented: $confirming) {
            Button("Download \(size)") {
                preferences.automaticSubtitles = true
                model.downloadSpeechModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Creating subtitles needs a speech model. Trimcode will download \(size) from \(SpeechModelFile.host) once and keep it in:\n\n\(folder)\n\nAfter that everything happens offline on this Mac's own hardware. Your videos and audio are never uploaded. You can delete the model here at any time.")
        }
    }

    @ViewBuilder
    private var status: some View {
        switch model.speechModel {
        case .missing:
            LabeledContent("Not downloaded") { downloadButton("Download \(size)…") }
        case .downloading(let fraction):
            ProgressView(value: fraction) { Text("Downloading \(size)…") } currentValueLabel: { Text(fraction, format: .percent.precision(.fractionLength(0))) }
            Button("Cancel Download") { model.cancelSpeechDownload() }
        case .installed:
            LabeledContent("Ready · \(size)") {
                HStack {
                    Button("Show in Finder") { FinderActions.reveal(model.speechModels.url(.speech).path(percentEncoded: false)) }
                    Button("Delete Model") {
                        model.deleteSpeechModel()
                        if model.speechModel == .missing { model.preferences.automaticSubtitles = false }
                    }
                    .disabled(model.helper.running?.kind == .speech)
                }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            downloadButton("Try Again…")
        }
    }

    private func downloadButton(_ title: String) -> some View {
        Button(title) { confirming = true }.accessibilityIdentifier("downloadSpeechModelButton")
    }
}
