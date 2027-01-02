import SwiftUI
import Store
import CaptureKit

/// Shown in the menu-bar popover and the main window's bar when a previous launch left orphaned recording
/// directories on disk (e.g. the app was `kill -9`'d mid-call). Offers to
/// re-transcribe the salvaged chunks into a session, or discard them.
struct RecoveryPrompt: View {
    @EnvironmentObject var env: AppEnvironment
    let dir: URL

    @State private var company = ""
    @State private var roundType: RoundType = .behavioral
    @State private var notes = ""
    /// Carried, not edited: a crashed call's plan still holds the grading criteria it was
    /// scheduled with, and a recovered session is inserted exactly once — criteria that
    /// don't come along here reach the debrief only on a re-coach.
    @State private var criteria = ""
    @State private var plannedCallId: Int64?
    @State private var isRecovering = false

    private var manifestDate: Date? { RecordingStore.readManifest(in: dir)?.startedAt }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Unsaved recording").font(.subheadline.weight(.semibold))
                    if let date = manifestDate {
                        Text("From \(date, style: .relative) ago")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                PrefillMenu(includeOldPlans: true, onPlanned: applyPlan, onCalendar: applyCalendar)
                    .fixedSize()
            }
            // The same menu the stop-form offers (in the header above). Without it, a crash
            // costs the planned call's round type, notes and grading criteria — the
            // annotations are only recoverable by retyping them.
            CompanyField(text: $company)
                .textFieldStyle(.roundedBorder)
            Picker("Round", selection: $roundType) {
                ForEach(env.roundTypes, id: \.self) { Text($0.displayName).tag($0) }
            }
            // The same latch as the stop-form, and the same undo: here criteria and the plan
            // claim are set at apply and otherwise released only by recovering or discarding.
            if !criteria.isEmpty {
                HStack(spacing: Spacing.xxs) {
                    StatusCapsule(text: "Grading criteria applied", color: .accentColor,
                                  systemImage: "text.badge.checkmark")
                    Button {
                        criteria = ""
                        plannedCallId = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Remove grading criteria")
                    .help("Don’t apply these criteria, and keep the planned call")
                }
                .help(criteria)
            }
            HStack {
                // Discarding throws away audio that cannot be re-recorded — say so with the
                // role. Recover stays an ordinary button: the popover may stack several of
                // these above a prominent "Start recording", and a column of blue buttons
                // makes none of them read as the primary action.
                Button("Discard", role: .destructive, action: confirmDiscard)
                    .disabled(isRecovering)
                Spacer()
                Button("Recover") {
                    isRecovering = true
                    Task {
                        let typed = env.canonicalCompany(company)
                        let name = typed.isEmpty ? Company.placeholderName : typed
                        await env.recover(dir,
                                          metadata: .init(company: name, roundType: roundType,
                                                          notes: notes, customInstructions: criteria),
                                          plannedCallId: plannedCallId)
                        isRecovering = false
                    }
                }
                .disabled(isRecovering)
            }
            .padding(.top, Spacing.xxs)
        }
        .card(padding: Spacing.m)
        // This surface never runs startRecording's refresh, and it is the one that shows up
        // after a crash — when the plan for the crashed call is exactly what's needed.
        .onAppear {
            env.refreshPlannedCalls()
            env.refreshRoundTypes()
        }
    }

    /// An NSAlert, not a SwiftUI dialog: a `MenuBarExtra` window can't reliably present one.
    private func confirmDiscard() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Discard this recording?"
        alert.informativeText = "The audio is deleted and can’t be transcribed or recovered."
        alert.addButton(withTitle: "Keep")
        alert.addButton(withTitle: "Discard").hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { env.discard(dir) }
    }

    private func applyPlan(_ plan: PlannedCall) {
        env.refreshRoundTypes()
        company = plan.companyName
        roundType = plan.roundType
        notes = AppEnvironment.contextNotes(role: plan.role, notes: plan.notes)
        criteria = plan.customInstructions
        plannedCallId = plan.id
    }

    private func applyCalendar(_ item: UpcomingInterview) {
        company = item.company
        notes = item.notes ?? ""
        criteria = ""
        plannedCallId = nil
        if let raw = item.roundType {
            let candidate = RoundType(rawValue: raw)
            // Gated for the same reason as AppEnvironment.apply: the Picker binds by tag.
            env.refreshRoundTypes()
            if env.roundTypes.contains(candidate) { roundType = candidate }
        }
    }
}
