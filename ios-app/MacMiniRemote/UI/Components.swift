import SwiftUI

/// Transient top banner for status and error messages.
struct BannerView: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .floatingCapsule()
        .padding(.horizontal, 16)
        .transition(.move(edge: .top).combined(with: .opacity))
        .accessibilityAddTraits(.isStaticText)
    }
}

/// Compact live stats readout (latency, frame rate, bandwidth, resolution).
struct StatsPill: View {
    let rttMs: Int?
    let fps: Int
    let kbps: Double
    let resolution: String
    let hdActive: Bool

    var body: some View {
        HStack(spacing: 10) {
            Label {
                Text(rttMs.map { "\($0)ms" } ?? "--")
            } icon: {
                Circle().fill(latencyColor).frame(width: 7, height: 7)
            }
            Text("\(fps)fps")
            Text(formattedBandwidth)
            if !resolution.isEmpty {
                Text(resolution)
                    .foregroundStyle(hdActive ? .green : .white.opacity(0.75))
            }
        }
        .font(.caption2.monospacedDigit().weight(.medium))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.45), in: Capsule())
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    private var latencyColor: Color {
        guard let rtt = rttMs else { return .gray }
        if rtt < 40 { return .green }
        if rtt < 120 { return .yellow }
        return .red
    }

    private var formattedBandwidth: String {
        kbps >= 1024 ? String(format: "%.1fMB/s", kbps / 1024) : String(format: "%.0fKB/s", kbps)
    }
}

/// Round translucent button used across the session toolbar.
struct ToolbarIconButton: View {
    let systemName: String
    var active: Bool = false
    var tint: Color = .accentColor
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: Theme.controlSize, height: Theme.controlSize)
                .foregroundStyle(active ? Color.black : Color.white)
                .background(active ? tint : Theme.controlFill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

extension ConnectionState {
    var displayText: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "正在连接…"
        case .waiting(let msg): return msg
        case .connected: return "已连接"
        case .failed(let msg): return msg
        }
    }
}
