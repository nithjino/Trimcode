import AppKit
import ConversionRuntime
import Foundation

/// Applies verification launch options (scripts/check-feasibility.sh, UI screenshot tests).
/// Inactive on normal launches.
@MainActor
enum EvidenceWriter {
    static func writeRequestedEvidence(model: AppModel) async {
        let options = model.options

        if let size = options.windowSize {
            try? await Task.sleep(for: .milliseconds(300))
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
                window.setContentSize(size)
                window.center()
            }
        }

        guard let path = options.feasibilityReportPath else { return }
        if let report = model.feasibility {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            do {
                try encoder.encode(report).write(to: URL(filePath: path), options: .atomic)
            } catch {
                FileHandle.standardError.write(Data("feasibility report write failed: \(error)\n".utf8))
            }
        }
        NSApp.terminate(nil)
    }
}
