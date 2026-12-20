import SwiftUI

/// The one progress view for installing and starting (#196): a checklist of
/// steps with how long each took, total time so far, a time-remaining range
/// with a bar for the step in progress, and a plain word when a step runs
/// over its usual time.
///
/// Used by the Setup Wizard's install step, the starting window, and the
/// update to a new included PsyNeuView (#186). A spinner and "still
/// starting" looked the same as a hang (#185); this shows what is happening.
@MainActor
struct InstallProgressView: View {
    let progress: InstallProgress
    /// Nil where the log is already on screen (the wizard shows it below).
    var onShowLogs: (() -> Void)?

    var body: some View {
        // Once a second: the elapsed times and the estimate move with the clock.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
        }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        let estimate = progress.estimate(at: now)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(progress.states(at: now), id: \.step) { state in
                    row(state, now: now)
                }
            }

            if !progress.hasFailed {
                if let fraction = estimate.currentFraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Current step")
                }
                HStack {
                    Text("Elapsed \(ProgressEstimate.clock(progress.elapsed(at: now)))")
                    Spacer()
                    if progress.currentStep != nil {
                        Text(ProgressEstimate.phrase(estimate))
                    }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)

                // A step waiting on GitHub says so (#160).
                if let note = progress.stepNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Why the first start after new packages is slow (#228).
                if let notice = progress.slowStartNotice(at: now) {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // The whole start, not one step, decides this (#117).
                if estimate.overrunning || estimate.stalled {
                    overrunNotice(overrunning: estimate.overrunning, stalled: estimate.stalled)
                }
            }
        }
    }

    private func row(_ state: ProgressEstimate.StepState, now: Date) -> some View {
        // A step past its own usual time says so on its row only (#117).
        StepRow(
            icon: icon(state.status),
            title: state.step.title,
            titleStyle: titleStyle(state.status),
            note: detail(state),
            noteStyle: detailStyle(state.step, now: now))
    }

    /// Pending and skipped steps read quieter than ones that ran.
    private func titleStyle(_ status: ProgressEstimate.StepState.Status) -> HierarchicalShapeStyle {
        switch status {
        case .pending, .skipped: return .secondary
        case .running, .done, .failed: return .primary
        }
    }

    @ViewBuilder private func icon(_ status: ProgressEstimate.StepState.Status) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle").foregroundStyle(.secondary)
        case .running:
            Image(systemName: "circle.inset.filled").foregroundStyle(Color.accentColor)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped:
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    /// The right-hand column: the clock for a step that ran, and for one in
    /// progress what it usually takes on this Mac (#232); for one not
    /// needed, why ("already up to date").
    private func detail(_ state: ProgressEstimate.StepState) -> String {
        switch state.status {
        case .pending:
            return ""
        case .running(let elapsed):
            let clock = ProgressEstimate.clock(elapsed)
            guard let usual = progress.usual(state.step) else { return clock }
            // "usually about 30 s after an update": like with like (#117).
            // The install row says what it is already; the suffix would
            // only push the time off the end of the row.
            let kind = state.step == .installPsyNeuLinkUpdate ? "" : progress.context(for: state.step).usualSuffix
            return "\(clock) · \(ProgressEstimate.usualPhrase(seconds: usual))\(kind)"
        case .done(let seconds):
            return ProgressEstimate.clock(seconds)
        case .skipped(let reason):
            return Self.skippedNote(reason)
        case .failed:
            return "failed"
        }
    }

    /// A skipped step's note: why, when it is known.
    static func skippedNote(_ reason: String?) -> String {
        reason.map { "skipped — \($0)" } ?? "not needed"
    }

    /// Plain functions, not ternaries in the view body (see below).
    private func detailStyle(_ step: ProgressStep, now: Date) -> AnyShapeStyle {
        if progress.isPastUsual(step, at: now) { return AnyShapeStyle(.orange) }
        return AnyShapeStyle(.secondary)
    }

    private func overrunLabel(_ overrunning: Bool) -> String {
        if overrunning { return "Taking longer than usual — still working." }
        return "Still working."
    }

    /// A plain property, not a ternary in the view body: those defeat the
    /// release build's type checker (see SetupWizardView).
    private var stalledAdvice: String {
        let whereToLook = onShowLogs == nil ? "The log below shows" : "Show Logs shows"
        return "This is taking much longer than expected. \(whereToLook) whether it is still doing "
            + "something. If it has stopped, quit PsyNeuView and open it again to try once more."
    }

    /// "Taking longer than usual" only when the whole start is late; a
    /// known-slow step that has stalled shows the advice without it (#117).
    @ViewBuilder private func overrunNotice(overrunning: Bool, stalled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(overrunLabel(overrunning), systemImage: "hourglass")
                    .foregroundStyle(.orange)
                if let onShowLogs {
                    Button("Show Logs", action: onShowLogs)
                        .controlSize(.small)
                }
            }
            if stalled {
                Text(stalledAdvice)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .font(.caption)
    }
}

/// One row of the checklist: the step's icon and name, and its note on the
/// right (a time, or why it was skipped). Nothing on it is ever cut off
/// (#153): a note too long to sit beside the name drops to its own line under
/// the row, starting a little in from the step name (#153: the owner chose left-aligned, slightly indented), and wraps if it must; the name wraps
/// rather than truncates. The full note is also the row's tooltip.
struct StepRow<Icon: View>: View {
    let icon: Icon
    let title: String
    let titleStyle: HierarchicalShapeStyle
    let note: String
    let noteStyle: AnyShapeStyle

    var body: some View {
        // The first layout that fits the width wins: beside the name when
        // there's room, as before; otherwise under it.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                iconView
                titleText
                Spacer(minLength: 12)
                noteText
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    iconView
                    titleText
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                noteText
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    // The name starts 24 pt in (icon 16 + gap 8); the note a little further.
                    .padding(.leading, 36)
                    .accessibilityIdentifier("install-step-note-below")
            }
        }
        .help(note)
        .accessibilityElement(children: .combine)
    }

    private var iconView: some View {
        icon.frame(width: 16)
    }

    private var titleText: some View {
        Text(title).foregroundStyle(titleStyle)
    }

    private var noteText: some View {
        Text(note)
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(noteStyle)
    }
}
