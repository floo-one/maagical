import AppKit
import Observation
import SwiftUI
import MaagicalCore

// MARK: - NotchIndicator

/// Black wings that grow out of the notch whenever Maagical is busy, like FreeFlow. The left
/// wing says what is happening (microphone, sparkles, speaker), the right wing how it is going:
/// the chosen listening style while dictating, a spinner while working, a moving waveform
/// symbol while speaking. Screens without a notch get the same shape hanging from the middle
/// of the menu bar.
///
/// One transparent, click-through panel stays on screen; the SwiftUI view inside it reads the
/// dictation and read states and draws nothing while idle.
@MainActor
final class NotchIndicator {
    private let panel: NSPanel
    private let layout = NotchLayout()
    private var screenObserver: NSObjectProtocol?

    init(dictation: DictationSession, reading: ReadSession, preferences: Preferences, holdTip: HoldTipModel,
         keyHealth: KeyHealth, level: @escaping @MainActor () -> Float,
         onOpenAccounts: @escaping @MainActor () -> Void) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        // Above the menu bar and full-screen apps, on every Space, never in Cmd-Tab or Exposé.
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let layout = layout
        let view = NotchIndicatorView(
            dictation: dictation,
            reading: reading,
            preferences: preferences,
            holdTip: holdTip,
            keyHealth: keyHealth,
            layout: layout,
            level: level,
            onOpenAccounts: onOpenAccounts,
            willShow: { [weak self] in self?.place() },
            setInteractive: { [weak self] interactive in self?.panel.ignoresMouseEvents = !interactive }
        )
        panel.contentView = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        place()
        panel.orderFrontRegardless()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
    }

    /// Centres the panel on the top edge of the screen the user is working on.
    private func place() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        layout.update(for: screen)
        let width = layout.notchWidth + 2 * NotchLayout.wingWidth
        // Room below the notch for the hold tip (D17) and clickable key-failure banner.
        let panelWidth = max(width + 2 * NotchLayout.tipOverhang, NotchLayout.bannerMinWidth)
        let height = layout.height + NotchLayout.tipHeight
        panel.setFrame(NSRect(x: screen.frame.midX - panelWidth / 2,
                              y: screen.frame.maxY - height,
                              width: panelWidth, height: height), display: true)
    }
}

/// The notch geometry of the current screen. Zero notch width on screens without one.
@MainActor
@Observable
final class NotchLayout {
    static let wingWidth: CGFloat = 40
    /// Below the notch: room for the hold tip or the red key-failure alert pill and its gap.
    static let tipHeight: CGFloat = 42
    /// Each side beyond the wings, so the tip's text fits.
    static let tipOverhang: CGFloat = 70
    /// Minimum panel width so the key-failure banner never clips on non-notched displays.
    static let bannerMinWidth: CGFloat = 420
    private(set) var notchWidth: CGFloat = 0
    private(set) var height: CGFloat = 24

    func update(for screen: NSScreen) {
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            notchWidth = screen.frame.width - left.width - right.width
            height = screen.safeAreaInsets.top
        } else {
            notchWidth = 0
            // The menu bar height; 24 pt when the menu bar hides itself.
            let menuBar = screen.frame.maxY - screen.visibleFrame.maxY
            height = menuBar > 0 ? menuBar : 24
        }
    }
}

// MARK: - View

private enum NotchPhase: Equatable {
    case hidden
    /// Dictation is recording.
    case listening
    /// A follow-up question is recording.
    case asking
    /// Dictation is transcribing, cleaning or pasting.
    case dictationWorking
    /// A dictation was just cancelled: a short flash instead of the wings simply vanishing.
    case cancelled
    /// A read is capturing the selection or waiting for the first audio.
    case preparing
    /// Smart read is waiting for the model.
    case thinking
    case speaking
    /// A stored API key failed authentication: clickable red drop-down banner below the notch.
    case keyFailed(KeyFailure)

    var symbol: String? {
        switch self {
        case .hidden: return nil
        case .listening, .dictationWorking: return "mic.fill"
        case .asking: return "questionmark.bubble.fill"
        case .cancelled: return "mic.slash.fill"
        case .preparing, .speaking: return "speaker.wave.2.fill"
        case .thinking: return "sparkles"
        case .keyFailed: return "exclamationmark.triangle.fill"
        }
    }

    var isKeyFailed: Bool {
        if case .keyFailed = self { return true }
        return false
    }
}

private struct NotchIndicatorView: View {
    let dictation: DictationSession
    let reading: ReadSession
    let preferences: Preferences
    let holdTip: HoldTipModel
    let keyHealth: KeyHealth
    let layout: NotchLayout
    let level: @MainActor () -> Float
    let onOpenAccounts: @MainActor () -> Void
    let willShow: @MainActor () -> Void
    let setInteractive: @MainActor (Bool) -> Void

    /// Dictation wins: it stops a running read (D3), so both are rarely busy at once.
    /// A recent API key failure still surfaces even if the ambient notch indicator is turned off.
    private var phase: NotchPhase {
        if preferences.notchIndicator {
            switch dictation.state {
            case .recording: return dictation.isAskingQuestion ? .asking : .listening
            case .transcribing, .cleaning, .pasting: return dictation.isAskingQuestion ? .thinking : .dictationWorking
            case .idle: if dictation.justCancelled { return .cancelled }
            }
            switch reading.state {
            case .idle, .awaitingConfirm: break
            case .capturing: return reading.isAnsweringQuestion ? .thinking : .preparing
            case .buffering: return .preparing
            case .transforming: return .thinking
            case .speaking: return .speaking
            }
        }
        if let failure = keyHealth.recentAlert {
            return .keyFailed(failure)
        }
        return .hidden
    }

    var body: some View {
        let phase = phase
        let shown = phase != .hidden
        let wing = NotchLayout.wingWidth
        VStack(spacing: 6) {
            HStack(spacing: 0) {
                Group {
                    if case .keyFailed = phase {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white, .red)
                            .contentTransition(.symbolEffect(.replace))
                    } else if let symbol = phase.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(phase == .listening || phase == .asking || phase == .speaking || phase == .cancelled ? 1 : 0.7))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: wing)
                Color.clear.frame(width: layout.notchWidth)
                Group {
                    switch phase {
                    case .listening, .asking: ListeningIndicator(style: preferences.listeningStyle, level: level)
                    case .dictationWorking, .preparing, .thinking: ProgressView().controlSize(.mini)
                    case .cancelled, .keyFailed:
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white, .red)
                            .transition(.scale.combined(with: .opacity))
                    case .speaking:
                        Image(systemName: "waveform")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
                    case .hidden: EmptyView()
                    }
                }
                .frame(width: wing)
            }
            .frame(width: shown ? layout.notchWidth + 2 * wing : max(layout.notchWidth, 1), height: layout.height)
            .background(.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
            .opacity(shown ? 1 : 0)

            if case .keyFailed(let failure) = phase {
                keyFailedBanner(failure)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if let tip = holdTip.text, shown {
                Text(tip)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(.black, in: Capsule())
                    .fixedSize()
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: phase)
        .animation(.easeOut(duration: 0.2), value: holdTip.text)
        .onAppear { setInteractive(phase.isKeyFailed) }
        .onChange(of: shown) { _, isShown in if isShown { willShow() } }
        .onChange(of: phase.isKeyFailed) { _, interactive in setInteractive(interactive) }
    }

    private func keyFailedBanner(_ failure: KeyFailure) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white, .red)
            Text("\(failure.key.displayName) key failed")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Button {
                keyHealth.dismissAlert()
                onOpenAccounts()
            } label: {
                Text("Open Accounts")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(Color.red, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            Button {
                keyHealth.dismissAlert()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss key alert")
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .frame(height: 30)
        .background(.black, in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.red.opacity(0.85), lineWidth: 1.5)
        }
        .fixedSize()
    }
}

private struct ListeningIndicator: View {
    let style: ListeningStyle
    let level: @MainActor () -> Float

    var body: some View {
        switch style {
        case .dot: Circle().fill(.red).frame(width: 8, height: 8)
        case .pulse: Pulse(level: level)
        case .bars: Waveform(level: level)
        }
    }
}

/// The red dot with a soft ring around it. The ring follows a smoothed level, so it swells
/// with speech instead of flickering with every syllable.
private struct Pulse: View {
    let level: @MainActor () -> Float
    @State private var smoothed: Double = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            ZStack {
                Circle()
                    .fill(.red.opacity(0.35))
                    .frame(width: 8 + 10 * smoothed, height: 8 + 10 * smoothed)
                Circle().fill(.red).frame(width: 8, height: 8)
            }
            .onChange(of: context.date) {
                // Rise quickly, fall slowly.
                let target = Double(level())
                smoothed += (target - smoothed) * (target > smoothed ? 0.35 : 0.08)
            }
        }
    }
}

/// Five bars that follow the microphone level, each with its own rhythm so silence still
/// breathes a little. Redraws only while it is on screen.
private struct Waveform: View {
    let level: @MainActor () -> Float
    private static let weights: [Double] = [0.55, 0.85, 1.0, 0.8, 0.6]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let loudness = Double(level())
            HStack(spacing: 2.5) {
                ForEach(Self.weights.indices, id: \.self) { i in
                    let wobble = 0.5 + 0.5 * sin(t * 9 + Double(i) * 1.3)
                    let amount = min(1, 0.12 + loudness * Self.weights[i] * (0.7 + 0.3 * wobble))
                    Capsule()
                        .fill(.white)
                        .frame(width: 2.5, height: 3 + 11 * amount)
                }
            }
            .animation(.linear(duration: 1 / 30), value: loudness)
        }
    }
}

/// The "Hold ⌥ , next time to ask a question" line under the notch, set by AppContainer on the
/// first three smart read taps (menu bar popover D17).
@MainActor
@Observable
final class HoldTipModel {
    var text: String?
}
