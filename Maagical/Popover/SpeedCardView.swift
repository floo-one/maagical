import AppKit
import SwiftUI
import MaagicalCore

/// Talking-speed sliders for Normal Read and Smart Read inside the menu bar popover.
/// Dragging previews live on an active read and persists once the drag finishes.
struct SpeedCardView: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        let active = container.session.activeReadKind
        VStack(alignment: .leading, spacing: 8) {
            SpeedControlRow(
                title: "Read",
                symbol: "waveform",
                accent: Palette.read,
                speed: container.presets.defaultPreset.speed,
                isActive: active == .read,
                onPreview: { container.previewSpeed($0, for: .read) },
                onCommit: { container.setReadSpeed($0) }
            )
            Divider().opacity(0.5)
            SpeedControlRow(
                title: "Smart Read",
                symbol: "sparkles",
                accent: Palette.smart,
                speed: container.preferences.smartReadSpeed,
                isActive: active == .smartRead,
                onPreview: { container.previewSpeed($0, for: .smartRead) },
                onCommit: { container.setSmartReadSpeed($0) }
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct SpeedControlRow: View {
    let title: String
    let symbol: String
    let accent: Color
    let speed: Double
    let isActive: Bool
    let onPreview: (Double) -> Void
    let onCommit: (Double) -> Void

    @State private var draft: Double?
    @State private var isEditing = false

    private var displayed: Double {
        SpeechSpeed.clamp(draft ?? speed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isActive ? accent : .secondary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .lineLimit(1)
                if isActive {
                    Circle()
                        .fill(accent)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                readout
            }
            HStack(spacing: 8) {
                stepButton(symbol: "minus", delta: -1, enabled: SpeechSpeed.canDecrease(displayed),
                           help: "Slower (Option-click for 0.05×)", accessibility: "Decrease \(title) speed")
                Slider(
                    value: Binding(
                        get: { displayed },
                        set: { value in
                            let clamped = SpeechSpeed.clamp(value)
                            if isEditing {
                                draft = clamped
                                onPreview(clamped)
                            } else {
                                draft = nil
                                onCommit(clamped)
                            }
                        }
                    ),
                    in: SpeechSpeed.range,
                    step: SpeechSpeed.step,
                    onEditingChanged: { editing in
                        isEditing = editing
                        if !editing, let value = draft {
                            draft = nil
                            onCommit(value)
                        }
                    }
                )
                .controlSize(.small)
                .tint(accent)
                .accessibilityLabel("\(title) speed")
                .accessibilityValue(SpeechSpeed.format(displayed))
                stepButton(symbol: "plus", delta: 1, enabled: SpeechSpeed.canIncrease(displayed),
                           help: "Faster (Option-click for 0.05×)", accessibility: "Increase \(title) speed")
            }
        }
    }

    @ViewBuilder
    private var readout: some View {
        let label = SpeechSpeed.format(displayed)
        if !SpeechSpeed.isDefault(displayed) {
            Button {
                draft = nil
                onCommit(SpeechSpeed.defaultSpeed)
            } label: {
                Text(label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(accent)
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(accent.opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Reset \(title) speed to 1.00×")
            .accessibilityLabel("Reset \(title) speed to 1.00×")
        } else {
            Text(label)
                .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(isActive ? accent : .secondary)
                .padding(.horizontal, 4)
                .frame(height: 19)
        }
    }

    private func stepButton(symbol: String, delta: Double, enabled: Bool, help: String, accessibility: String) -> some View {
        Button {
            let increment = NSEvent.modifierFlags.contains(.option) ? SpeechSpeed.step : SpeechSpeed.buttonStep
            let next = SpeechSpeed.stepped(displayed, by: delta * increment)
            draft = nil
            onCommit(next)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.45))
                .frame(width: 22, height: 22)
                .background(Palette.idleDot, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(accessibility)
    }
}
