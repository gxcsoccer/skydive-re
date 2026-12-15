import SwiftUI
import AppKit

struct ComposerView: View {
    @ObservedObject var controller: SkydiveController
    var onClose: () -> Void
    var onOpenPermissions: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !controller.lastAssistantMessage.isEmpty {
                ScrollView {
                    Text(controller.lastAssistantMessage)
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.07, alpha: 0.88)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
            }

            HStack(spacing: 10) {
                statusOrb
                TextField("Ask Skydive to do something…", text: $controller.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .onSubmit { controller.submitDraft() }
                    .padding(.vertical, 7)
                    .help("Type an instruction and press Return")

                composerButton(
                    systemName: controller.isMicrophoneOn ? "mic.fill" : "mic.slash.fill",
                    active: controller.isMicrophoneOn,
                    help: controller.isMicrophoneOn ? "Mute microphone" : "Start voice input"
                ) {
                    controller.toggleMicrophone()
                }

                Button(action: { controller.toggleActionSpeed() }) {
                    Text(speedLetter)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .frame(width: 28, height: 28)
                        .foregroundStyle(.primary)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Action speed: \(controller.actionSpeed.rawValue) (click to change)")

                composerButton(systemName: "stop.fill", active: false, help: "Stop the task") {
                    controller.stopTask()
                }
                composerButton(systemName: "xmark", active: false, help: "Hide composer (⌃Space to reopen)") {
                    onClose()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )

            if let warning = controller.permissionWarning, !warning.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.system(size: 12))
                    Text(warning)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Settings") { onOpenPermissions() }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                }
                .padding(.horizontal, 10)
            }

            HStack(spacing: 8) {
                Text(controller.status.text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if !controller.usageSummary.isEmpty {
                    Text(controller.usageSummary)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text("⌃Space")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .padding(.horizontal, 10)
        }
        .padding(12)
        .frame(width: 700)
        .background(Color.clear)
    }

    private var speedLetter: String {
        switch controller.actionSpeed {
        case .deliberate: return "D"
        case .balanced: return "B"
        case .fast: return "F"
        }
    }

    private var statusOrb: some View {
        ZStack {
            Circle()
                .fill(statusColor.opacity(0.18))
                .frame(width: 30, height: 30)
            Image(systemName: statusSymbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(statusColor)
        }
        .help(controller.status.text)
    }

    private var statusColor: Color {
        switch controller.status {
        case .idle: return .secondary
        case .listening, .hearing: return .green
        case .transcribing, .capturing, .thinking, .acting, .waitingForConfirmation: return .blue
        case .speaking: return .purple
        case .finished: return .green
        case .stopped: return .orange
        case .failed: return .red
        }
    }

    private var statusSymbol: String {
        switch controller.status {
        case .listening, .hearing: return controller.isMicrophoneOn ? "waveform" : "ear"
        case .transcribing: return "waveform.badge.mic"
        case .capturing: return "viewfinder"
        case .thinking: return "sparkles"
        case .acting: return "cursorarrow.click"
        case .waitingForConfirmation: return "hand.raised.fill"
        case .speaking: return "speaker.wave.2.fill"
        case .finished: return "checkmark"
        case .stopped: return "stop.fill"
        case .failed: return "exclamationmark"
        case .idle: return "sparkles"
        }
    }

    private func composerButton(systemName: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(active ? Color.white : Color.primary)
                .background(Circle().fill(active ? Color.accentColor : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
