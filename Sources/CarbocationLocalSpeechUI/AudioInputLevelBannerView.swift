import CarbocationLocalSpeech
import SwiftUI

/// Compact live audio input level meter showing the active capture source and signal strength.
public struct AudioInputLevelMeterView: View {
    public var sourceLabel: String
    public var systemImageName: String
    public var monitor: AudioInputSilenceMonitor
    public var isActive: Bool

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
    }

    public var body: some View {
        HStack(spacing: 10) {
            Label(sourceLabel, systemImage: systemImageName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? (monitor.isSustainedSilence ? Color.orange : Color.primary) : Color.secondary)
                .lineLimit(1)

            GeometryReader { geometry in
                let level = isActive ? monitor.normalizedLevel : 0
                let fillWidth = max(0, min(geometry.size.width, geometry.size.width * level))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))

                    if fillWidth > 0 {
                        Capsule()
                            .fill(meterGradient)
                            .frame(width: fillWidth)
                            .animation(.easeOut(duration: 0.08), value: level)
                    }
                }
            }
            .frame(height: 8)

            Text(statusBadgeText)
                .font(.caption2.monospaced())
                .foregroundStyle(statusBadgeColor)
                .frame(minWidth: 52, alignment: .trailing)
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
        if monitor.isSustainedSilence {
            return "Silent"
        }
        guard let latest = monitor.latestLevel else {
            return "Ready"
        }
        return String(format: "%.0f%%", monitor.normalizedLevel * 100) + (latest.peak >= 0.98 ? "!" : "")
    }

    private var statusBadgeColor: Color {
        guard isActive else { return .secondary }
        if monitor.isSustainedSilence {
            return .orange
        }
        if monitor.normalizedLevel > 0.05 {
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
