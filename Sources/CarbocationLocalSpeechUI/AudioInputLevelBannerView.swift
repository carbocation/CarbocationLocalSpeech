import CarbocationLocalSpeech
import Observation
import SwiftUI

/// Isolated `@Observable` live-audio level store so 10 Hz `AudioLevel` events only
/// redraw the compact level meter / silence banner leaf views without invalidating
/// enclosing settings or transcript view trees.
@MainActor
@Observable
public final class AudioInputMonitorStore {
    @ObservationIgnored private var underlyingMonitor: AudioInputSilenceMonitor

    public private(set) var displayLevel: Double = 0
    public private(set) var isSustainedSilence = false
    public private(set) var silentSeconds = 0
    public private(set) var hasReceivedLevel = false
    public private(set) var isClipping = false

    public init(monitor: AudioInputSilenceMonitor = AudioInputSilenceMonitor()) {
        self.underlyingMonitor = monitor
        syncPublishedState()
    }

    public var snapshot: AudioInputSilenceMonitor {
        underlyingMonitor
    }

    public func record(_ level: AudioLevel) {
        underlyingMonitor.record(level)
        syncPublishedState()
    }

    public func reset() {
        underlyingMonitor.reset()
        syncPublishedState()
    }

    private func syncPublishedState() {
        let quantizedLevel = Double(Int((underlyingMonitor.normalizedLevel * 100.0).rounded())) / 100.0
        if quantizedLevel != displayLevel {
            displayLevel = quantizedLevel
        }
        let nextSilent = underlyingMonitor.isSustainedSilence
        if nextSilent != isSustainedSilence {
            isSustainedSilence = nextSilent
        }
        let nextSilentSeconds = nextSilent
            ? max(1, Int(underlyingMonitor.continuousSilenceDuration.rounded(.down)))
            : 0
        if nextSilentSeconds != silentSeconds {
            silentSeconds = nextSilentSeconds
        }
        let nextHasReceived = underlyingMonitor.latestLevel != nil
        if nextHasReceived != hasReceivedLevel {
            hasReceivedLevel = nextHasReceived
        }
        let nextClipping = (underlyingMonitor.latestLevel?.peak ?? 0) >= 0.98
        if nextClipping != isClipping {
            isClipping = nextClipping
        }
    }
}

/// Compact live audio input level meter showing the active capture source and signal strength.
/// Uses GPU-composited `scaleEffect` rather than width-animated layout so updates never
/// trigger parent `NSHostingView` layout passes.
public struct AudioInputLevelMeterView: View {
    public var sourceLabel: String
    public var systemImageName: String
    public var monitor: AudioInputSilenceMonitor
    public var isActive: Bool
    private var displayLevelOverride: Double?
    private var isSustainedSilenceOverride: Bool?
    private var hasReceivedLevelOverride: Bool?
    private var isClippingOverride: Bool?

    public init(
        sourceLabel: String,
        systemImageName: String,
        monitor: AudioInputSilenceMonitor,
        isActive: Bool
    ) {
        self.sourceLabel = sourceLabel
        self.systemImageName = systemImageName
        self.monitor = monitor
        self.isActive = isActive
        self.displayLevelOverride = nil
        self.isSustainedSilenceOverride = nil
        self.hasReceivedLevelOverride = nil
        self.isClippingOverride = nil
    }

    public init(
        sourceLabel: String,
        systemImageName: String,
        displayLevel: Double,
        isSustainedSilence: Bool,
        hasReceivedLevel: Bool,
        isClipping: Bool = false,
        isActive: Bool
    ) {
        self.sourceLabel = sourceLabel
        self.systemImageName = systemImageName
        self.monitor = AudioInputSilenceMonitor()
        self.isActive = isActive
        self.displayLevelOverride = min(1.0, max(0.0, displayLevel))
        self.isSustainedSilenceOverride = isSustainedSilence
        self.hasReceivedLevelOverride = hasReceivedLevel
        self.isClippingOverride = isClipping
    }

    private var effectiveLevel: Double {
        displayLevelOverride ?? monitor.normalizedLevel
    }

    private var effectiveSustainedSilence: Bool {
        isSustainedSilenceOverride ?? monitor.isSustainedSilence
    }

    private var effectiveHasReceivedLevel: Bool {
        hasReceivedLevelOverride ?? (monitor.latestLevel != nil)
    }

    private var effectiveIsClipping: Bool {
        isClippingOverride ?? ((monitor.latestLevel?.peak ?? 0) >= 0.98)
    }

    public var body: some View {
        let level = isActive ? effectiveLevel : 0

        HStack(spacing: 10) {
            Label(sourceLabel, systemImage: systemImageName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? (effectiveSustainedSilence ? Color.orange : Color.primary) : Color.secondary)
                .lineLimit(1)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))

                Capsule()
                    .fill(meterGradient)
                    .scaleEffect(x: max(0.0001, level), y: 1, anchor: .leading)
                    .opacity(level > 0 ? 1 : 0)
            }
            .frame(height: 8)
            .clipped()

            Text(statusBadgeText)
                .font(.caption2.monospaced())
                .foregroundStyle(statusBadgeColor)
                .frame(width: 56, alignment: .trailing)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(sourceLabel) input level")
        .accessibilityValue(statusBadgeText)
    }

    private var meterGradient: LinearGradient {
        LinearGradient(
            colors: [.green, .green, .yellow, .orange],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private var statusBadgeText: String {
        guard isActive else { return "Idle" }
        if effectiveSustainedSilence {
            return "Silent"
        }
        guard effectiveHasReceivedLevel else {
            return "Ready"
        }
        return String(format: "%.0f%%", effectiveLevel * 100) + (effectiveIsClipping ? "!" : "")
    }

    private var statusBadgeColor: Color {
        guard isActive else { return .secondary }
        if effectiveSustainedSilence {
            return .orange
        }
        if effectiveLevel > 0.05 {
            return .green
        }
        return .secondary
    }
}

/// Inline amber warning banner shown when the active capture input stays silent,
/// with an optional one-click action to switch input sources.
public struct AudioInputSilenceWarningBanner: View {
    public var title: String
    public var message: String
    public var actionTitle: String?
    public var actionSystemImageName: String?
    public var action: (() -> Void)?

    public init(
        title: String,
        message: String,
        actionTitle: String? = nil,
        actionSystemImageName: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.actionSystemImageName = actionSystemImageName
        self.action = action
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if let actionTitle, let action {
                Button(action: action) {
                    if let actionSystemImageName {
                        Label(actionTitle, systemImage: actionSystemImageName)
                    } else {
                        Text(actionTitle)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
