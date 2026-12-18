import ConversionCore
import ConversionRuntime
import SwiftUI

/// Real (not fixture) setup state shown when FFmpeg/FFprobe cannot be used.
/// Distinguishes "not installed" from "the program you chose is broken" (specification 4.3, 8.1).
struct ToolSetupView: View {
    let model: AppModel

    private var report: ToolDiscoveryReport? { model.toolState.report }
    private var explicitSelectionFailed: Bool { report?.usedExplicitSelection == true }

    var body: some View {
        ContentUnavailableView {
            Label(explicitSelectionFailed
                  ? "The FFmpeg installation you chose can't be used."
                  : Planner.toolsNeededMessage,
                  systemImage: "wrench.and.screwdriver")
        } description: {
            VStack(spacing: 10) {
                Text(explicitSelectionFailed
                     ? "VideoConverter keeps using the programs you chose and does not switch to another installation on its own."
                     : "They are installed separately from VideoConverter, for example with Homebrew. VideoConverter never installs or changes them.")
                if let report {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(ToolKind.allCases, id: \.self) { kind in
                            ToolStatusLine(kind: kind, status: report.status(for: kind), showsRecovery: true)
                        }
                    }
                    .font(.callout)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 520, alignment: .leading)
                }
            }
        } actions: {
            // M1 finding: three buttons in one row truncated "Use Automatic Discovery" at the
            // default width. Recovery actions must never be truncated (specification 4.4).
            HStack {
                Button("Locate Tools…") { ToolLocatorPanel.locate(model: model) }
                Button("Check Again") { Task { await model.checkTools() } }
            }
            .fixedSize()
            if explicitSelectionFailed {
                Button("Use Automatic Discovery") { Task { await model.select(nil) } }
                    .fixedSize()
            }
            Link("How to Install FFmpeg", destination: URL(string: "https://ffmpeg.org/download.html#build-mac")!)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("toolSetupView")
    }
}

struct ToolStatusLine: View {
    let kind: ToolKind
    let status: ToolStatus
    var showsRecovery = false

    var body: some View {
        switch status {
        case .ready(let tool):
            Label("\(kind.displayName) \(tool.version.versionText) found", systemImage: "checkmark.circle")
        case .problem(let problem):
            VStack(alignment: .leading, spacing: 2) {
                Label("\(kind.displayName): \(problem.summary)", systemImage: "xmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
                if showsRecovery {
                    Text(problem.recovery)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 26)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}
