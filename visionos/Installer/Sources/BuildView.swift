// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Build: the script's steps as they happen, what it is doing now, and its full output.
struct BuildView: View {
    @EnvironmentObject private var model: InstallerModel

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Build") {
                if let job = model.job { ElapsedTime(job: job).padding(.bottom, 3) }
            }
            .padding(.horizontal, 16)
            if let job = model.job {
                JobView(job: job, log: job.log)
                    .id(job.id)
            } else {
                empty
            }
        }
    }

    /// Wheel Wizard's EmptyPageInfo.
    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            WheelShape().filled(Palette.neutral800)
                .frame(width: 110, height: 110)
                .padding(.bottom, 10)
            Text("Nothing is being built")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(Palette.neutral400)
            Text("Start on Home. The steps and their output show here.")
                .font(.system(size: 13))
                .foregroundStyle(Palette.neutral500)
            Button("Go to Home") { model.page = .home }
                .buttonStyle(.launcherSecondary)
                .padding(.top, 10)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ElapsedTime: View {
    @ObservedObject var job: Job

    var body: some View {
        TimelineView(.periodic(from: job.started, by: 1)) { timeline in
            let seconds = Int((job.ended ?? timeline.date).timeIntervalSince(job.started))
            StateBox(text: seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                                           : String(format: "%d:%02d", max(seconds, 0) / 60, max(seconds, 0) % 60),
                     systemImage: "clock")
        }
    }
}

private struct JobView: View {
    @ObservedObject var job: Job
    @ObservedObject var log: BuildLog
    @EnvironmentObject private var model: InstallerModel
    @AppStorage("showsOutput") private var showsOutput = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let banner { banner }
                    if job.hasSteps {
                        RowGroup {
                            ForEach(job.progress.steps) { StepRow(step: $0, progress: job.progress, running: job.state == .running) }
                        }
                    } else {
                        RowGroup {
                            Row(title: job.kind.title, detail: job.progress.figures, state: job.state == .running ? nil : job.state == .succeeded ? .ok : .missing) {
                                if job.state == .running { LauncherProgress(fraction: job.progress.fraction).controlSize(.small).frame(width: 150) }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            // With the output open, it gets the larger share.
            .frame(maxHeight: showsOutput ? 250 : .infinity)
            if showsOutput {
                LogTextView(log: log)
                    .background(Palette.neutral900, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .frame(maxHeight: .infinity)
            }
            buttons
                .padding(16)
        }
    }

    private var banner: Banner? {
        let progress = job.progress
        if progress.waitingForHeadset {
            return Banner(text: "The headset cannot be reached. Put it on and unlock it: this goes on by itself.", kind: .warning)
        }
        switch job.state {
        case .running:
            return nil
        case .cancelled:
            return Banner(text: "Cancelled. What was finished is kept, so the next run goes on from there.")
        case .failed:
            var text = progress.failure ?? "It stopped before it was done."
            // The compiler's own words say more than the step that failed.
            for error in progress.toolErrors.suffix(3) { text += "\n\n\(error)" }
            if !progress.hints.isEmpty { text += "\n\n" + progress.hints.joined(separator: "\n") }
            return Banner(text: text, kind: .danger)
        case .succeeded:
            guard job.hasSteps else { return Banner(text: "Done.", kind: .success) }
            guard model.settings.installs || job.kind == .signAgain else {
                return Banner(text: "The app is built. It is in build-visionos/Release-xros, in the project's folder.", kind: .success)
            }
            var text = "All set. Put the headset on and open WiiCompiled Vision."
            text += "\n\nThe first time, visionOS wants you to trust the app: Settings > General > VPN & Device Management."
            if model.settings.game == .retroRewind, job.kind == .build {
                text += "\n\nFor Retro Rewind, choose it on the app's Home and press Download Retro Rewind."
            }
            return Banner(text: text, kind: .success)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button { showsOutput.toggle() } label: {
                Label(showsOutput ? "Hide output" : "Show output", systemImage: "text.alignleft")
            }
            .buttonStyle(.launcherSecondary)
            if let file = log.file {
                Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.launcherIcon())
                    .help("Show the full log in Finder")
                    .accessibilityLabel("Show the full log in Finder")
            }
            Spacer()
            switch job.state {
            case .running:
                Button("Cancel") { model.cancel() }.buttonStyle(.launcherDanger)
            case .failed, .cancelled:
                Button { model.retry() } label: { Label("Try again", systemImage: "arrow.clockwise") }.buttonStyle(.launcherPrimary)
            case .succeeded:
                Button("Done") { model.page = job.hasSteps ? .home : .mac }.buttonStyle(.launcherPrimary)
            }
        }
    }
}

private struct StepRow: View {
    let step: BuildProgress.Step
    let progress: BuildProgress
    let running: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon
                .font(.system(size: 17))
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(step.title)
                    .font(.system(size: 14, weight: step.state == .active ? .medium : .regular))
                    .foregroundStyle(step.state == .pending || step.state == .skipped ? Palette.neutral500 : Palette.neutral200)
                    .frame(minHeight: 20)
                if step.state == .active && running {
                    HStack {
                        Text(progress.activity.isEmpty ? step.detail : progress.activity)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(progress.figures).monospacedDigit().lineLimit(1).layoutPriority(1)
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.neutral400)
                    if let fraction = progress.fraction { LauncherProgress(fraction: fraction).padding(.vertical, 3) }
                } else if step.state == .done || step.state == .failed, !step.detail.isEmpty {
                    Text(step.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.neutral400)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            if step.state == .skipped {
                Text("Not needed")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.neutral500)
                    .frame(minHeight: 20)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(step.state == .active ? Palette.neutral800 : Palette.neutral900, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch step.state {
        case .pending: Image(systemName: "circle").foregroundStyle(Palette.neutral600)
        case .active: ProgressView().controlSize(.small).tint(Palette.primary400)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.primary400)
        case .skipped: Image(systemName: "minus.circle").foregroundStyle(Palette.neutral600)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Palette.danger400)
        }
    }
}

/// The output, in AppKit's text view: thousands of lines, appended to several times a second.
private struct LogTextView: NSViewRepresentable {
    @ObservedObject var log: BuildLog

    final class Coordinator {
        /// How many of the log's lines are in the view, dropped ones included.
        var shown = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 8, height: 8)
            text.layoutManager?.allowsNonContiguousLayout = true
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage else { return }
        let end = log.dropped + log.lines.count
        guard end > context.coordinator.shown else { return }
        let new = log.lines.suffix(end - max(context.coordinator.shown, log.dropped))
        context.coordinator.shown = end
        // Follow the end, unless the player scrolled up to read something.
        let visible = scroll.contentView.bounds
        let atEnd = visible.maxY >= text.frame.height - 40
        storage.append(NSAttributedString(string: new.joined(separator: "\n") + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor(Palette.neutral300),
        ]))
        if atEnd { DispatchQueue.main.async { text.scrollToEndOfDocument(nil) } }
    }
}
