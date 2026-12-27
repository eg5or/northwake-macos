import SwiftUI
import VeilWidgetShared
import WidgetKit

// MARK: - Root Entry View

struct VeilWidgetEntryView: View {
    let entry: VeilWidgetEntry

    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                VeilSmallWidgetView(snapshot: entry.snapshot)
            case .systemMedium:
                VeilMediumWidgetView(snapshot: entry.snapshot)
            case .systemLarge:
                VeilLargeWidgetView(snapshot: entry.snapshot)
            default:
                VeilSmallWidgetView(snapshot: entry.snapshot)
            }
        }
        .containerBackground(for: .widget) {
            WidgetSurfaceBackground()
        }
    }
}

// MARK: - Palette

private enum WidgetPalette {
    static func emerald(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.29, green: 0.87, blue: 0.50) // #4ADE80
            : Color(red: 0.09, green: 0.64, blue: 0.29) // #16A34A
    }

    static func dot(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.20, green: 0.78, blue: 0.35) // #34C759
            : Color(red: 0.09, green: 0.64, blue: 0.29)
    }

    static func pingAccent(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.29, green: 0.87, blue: 0.50)
            : Color(red: 0.08, green: 0.50, blue: 0.24)
    }

    static let hairlineOpacity: Double = 0.14
}

// MARK: - Calm Frosted Surface

private struct WidgetSurfaceBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if renderingMode != .fullColor {
            Color.clear
        } else {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.17, green: 0.18, blue: 0.20),
                       Color(red: 0.11, green: 0.11, blue: 0.13)]
                    : [Color(red: 0.99, green: 0.99, blue: 1.0),
                       Color(red: 0.95, green: 0.96, blue: 0.975)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

// MARK: - Small Widget

private struct VeilSmallWidgetView: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VeilLogoMark(snapshot: snapshot, size: 26)
                Spacer(minLength: 8)
                PowerCircleButton(snapshot: snapshot, size: 30)
            }

            Spacer(minLength: 10)

            VStack(alignment: .leading, spacing: 3) {
                StatusLine(snapshot: snapshot, includeModeWhenConnected: true)

                ServerTitle(flag: snapshot.activeServerFlag,
                            name: snapshot.activeServerName,
                            size: 15)

                MetaLine(snapshot: snapshot, showTimerAndPing: true)
            }
        }
        .padding(1)
    }
}

// MARK: - Medium Widget

private struct VeilMediumWidgetView: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        HStack(spacing: 14) {
            // Left summary & monochrome action pill.
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    VeilLogoMark(snapshot: snapshot, size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Northwake")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                        CompactStatusSubtitle(snapshot: snapshot)
                    }
                }

                Spacer(minLength: 6)

                VStack(alignment: .leading, spacing: 2) {
                    ServerTitle(flag: snapshot.activeServerFlag,
                                name: snapshot.activeServerName,
                                size: 15)
                    ActiveDetailSubtitle(snapshot: snapshot)
                }

                Spacer(minLength: 8)

                MonochromeActionButton(snapshot: snapshot, fullWidth: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Quiet hairline divider.
            Rectangle()
                .fill(Color.primary.opacity(WidgetPalette.hairlineOpacity))
                .frame(width: 0.5)
                .padding(.vertical, 2)

            // Right borderless server list (up to 3).
            Group {
                if snapshot.servers.isEmpty {
                    Text("Add a server in Northwake")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    let items = Array(snapshot.servers.prefix(3))
                    VStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, server in
                            ServerRow(server: server,
                                      isLiveConnected: snapshot.isConnected && server.isSelected,
                                      showProtocol: false,
                                      showUnit: false,
                                      verticalPadding: 8)
                            if index < items.count - 1 {
                                HairlineDivider()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .frame(width: 152)
        }
        .padding(1)
    }
}

// MARK: - Large Widget

private struct VeilLargeWidgetView: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header separated by a single hairline rule.
            HStack(alignment: .center, spacing: 10) {
                VeilLogoMark(snapshot: snapshot, size: 32)

                VStack(alignment: .leading, spacing: 2) {
                    ServerTitle(flag: snapshot.activeServerFlag,
                                name: snapshot.activeServerName,
                                size: 15.5)
                    LargeHeaderSubtitle(snapshot: snapshot)
                }

                Spacer(minLength: 8)

                MonochromeActionButton(snapshot: snapshot, fullWidth: false)
                    .fixedSize()
            }
            .padding(.bottom, 12)

            HairlineDivider()

            if snapshot.servers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Open Northwake to add servers")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let items = Array(snapshot.servers.prefix(6))
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, server in
                        ServerRow(server: server,
                                  isLiveConnected: snapshot.isConnected && server.isSelected,
                                  showProtocol: true,
                                  showUnit: true,
                                  verticalPadding: 9)
                        if index < items.count - 1 {
                            HairlineDivider()
                        }
                    }
                }
                .padding(.top, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(2)
    }
}

// MARK: - Northwake mark

private struct NorthwakeMark: Shape {
    func path(in rect: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        var path = Path()
        path.move(to: p(0.65, 0.02))
        path.addLine(to: p(0.42, 0.55))
        path.addLine(to: p(0, 0.80))
        path.closeSubpath()
        path.move(to: p(0.68, 0.07))
        path.addLine(to: p(1, 0.84))
        path.addLine(to: p(0.5, 0.56))
        path.closeSubpath()
        path.move(to: p(0, 1))
        path.addCurve(to: p(0.50, 0.70), control1: p(0.2, 0.86), control2: p(0.32, 0.65))
        path.addCurve(to: p(1, 0.94), control1: p(0.7, 0.76), control2: p(0.76, 0.92))
        path.addCurve(to: p(0.45, 0.87), control1: p(0.78, 1.07), control2: p(0.6, 0.87))
        path.addCurve(to: p(0, 1), control1: p(0.24, 0.86), control2: p(0.19, 0.98))
        return path
    }
}

private struct VeilLogoMark: View {
    let snapshot: WidgetSnapshot
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        NorthwakeMark().fill(fillColor)
        .frame(width: size, height: size)
        .widgetAccentable()
    }

    private var fillColor: Color {
        if renderingMode != .fullColor { return .primary }
        if snapshot.isConnected { return WidgetPalette.emerald(for: colorScheme) }
        if snapshot.isConnecting { return .orange }
        return Color.primary.opacity(0.85)
    }
}

// MARK: - Components

private struct HairlineDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(WidgetPalette.hairlineOpacity))
            .frame(height: 0.5)
    }
}

private struct StatusDot: View {
    let snapshot: WidgetSnapshot
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        ZStack {
            if renderingMode == .fullColor, snapshot.isConnected {
                Circle()
                    .fill(WidgetPalette.dot(for: colorScheme).opacity(0.20))
                    .frame(width: size + 5, height: size + 5)
            }
            Circle()
                .fill(dotColor)
                .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .widgetAccentable()
    }

    private var dotColor: Color {
        if renderingMode != .fullColor { return .primary }
        if snapshot.isConnected { return WidgetPalette.dot(for: colorScheme) }
        if snapshot.isConnecting { return .orange }
        return Color.primary.opacity(0.32)
    }
}

private struct StatusLine: View {
    let snapshot: WidgetSnapshot
    let includeModeWhenConnected: Bool

    var body: some View {
        HStack(spacing: 6) {
            StatusDot(snapshot: snapshot, size: 6)
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(snapshot.isConnected ? .primary : .secondary)
                .opacity(snapshot.isConnected ? 0.92 : 1.0)
                .lineLimit(1)
        }
    }

    private var label: String {
        if snapshot.isConnected {
            return includeModeWhenConnected ? snapshot.modeLabel : "Connected"
        }
        if snapshot.isConnecting { return "Connecting…" }
        return "Disconnected"
    }
}

private struct CompactStatusSubtitle: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        HStack(spacing: 4.5) {
            StatusDot(snapshot: snapshot, size: 5)
            if snapshot.isConnected, let since = snapshot.connectedSince {
                HStack(spacing: 0) {
                    Text("\(snapshot.modeLabel) · ")
                    Text(since, style: .timer)
                        .monospacedDigit()
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            } else if snapshot.isConnecting {
                Text("Connecting…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("Disconnected")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct ActiveDetailSubtitle: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        let proto = snapshot.servers.first(where: { $0.id == snapshot.activeServerID })?.protocolLabel
            ?? snapshot.servers.first(where: { $0.isSelected })?.protocolLabel
            ?? ""
        let parts: [String] = [
            proto,
            snapshot.activePingMs.map { "\($0) ms" } ?? "",
        ].filter { !$0.isEmpty }

        Group {
            if !parts.isEmpty {
                Text(parts.joined(separator: " · "))
            } else if snapshot.totalServers > 0 {
                Text("\(snapshot.totalServers) servers")
            } else {
                Text("Ready")
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

private struct MetaLine: View {
    let snapshot: WidgetSnapshot
    let showTimerAndPing: Bool

    var body: some View {
        Group {
            if showTimerAndPing, snapshot.isConnected, let since = snapshot.connectedSince {
                HStack(spacing: 0) {
                    Text(since, style: .timer)
                        .monospacedDigit()
                    if let ping = snapshot.activePingMs {
                        Text(" · \(ping) ms")
                            .monospacedDigit()
                    }
                }
            } else if snapshot.isConnecting {
                Text("Establishing tunnel…")
            } else if snapshot.totalServers > 0 {
                Text("\(snapshot.totalServers) servers")
            } else if let ping = snapshot.activePingMs {
                Text("\(ping) ms")
                    .monospacedDigit()
            } else {
                Text(snapshot.powerURL == nil ? "Select a server in Northwake" : "Tap to connect")
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

private struct LargeHeaderSubtitle: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        HStack(spacing: 5) {
            StatusDot(snapshot: snapshot, size: 5.5)
            if snapshot.isConnected, let since = snapshot.connectedSince {
                HStack(spacing: 0) {
                    Text("\(snapshot.modeLabel) · ")
                    Text(since, style: .timer)
                        .monospacedDigit()
                    if let ping = snapshot.activePingMs {
                        Text(" · \(ping) ms")
                            .monospacedDigit()
                    }
                }
            } else if snapshot.isConnecting {
                Text("Connecting…")
            } else if snapshot.totalServers > 0 {
                Text("Disconnected · \(snapshot.totalServers) servers")
            } else {
                Text("Disconnected")
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

private struct ServerTitle: View {
    let flag: String
    let name: String
    let size: CGFloat

    var body: some View {
        HStack(spacing: 5) {
            if !flag.isEmpty {
                Text(flag)
                    .font(.system(size: size))
            }
            Text(name)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }
}

private struct PowerCircleButton: View {
    let snapshot: WidgetSnapshot
    let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        WidgetActionLink(destination: snapshot.powerURL) {
            Image(systemName: "power")
                .accessibilityLabel(Text(snapshot.powerLabel))
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(backgroundFill)
                )
                .overlay(
                    Circle()
                        .strokeBorder(borderColor, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .widgetAccentable()
    }

    private var foregroundColor: Color {
        if renderingMode != .fullColor { return .primary }
        if snapshot.isConnected { return WidgetPalette.emerald(for: colorScheme) }
        if snapshot.isConnecting { return .orange }
        return Color.primary.opacity(0.85)
    }

    private var backgroundFill: Color {
        if renderingMode != .fullColor { return Color.primary.opacity(0.14) }
        if snapshot.isConnected {
            return WidgetPalette.dot(for: colorScheme).opacity(colorScheme == .dark ? 0.20 : 0.14)
        }
        if snapshot.isConnecting { return Color.orange.opacity(0.18) }
        return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
    }

    private var borderColor: Color {
        if renderingMode != .fullColor { return Color.primary.opacity(0.18) }
        if snapshot.isConnected {
            return WidgetPalette.dot(for: colorScheme).opacity(colorScheme == .dark ? 0.34 : 0.26)
        }
        if snapshot.isConnecting { return Color.orange.opacity(0.32) }
        return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
    }
}

private struct MonochromeActionButton: View {
    let snapshot: WidgetSnapshot
    let fullWidth: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        WidgetActionLink(destination: snapshot.powerURL) {
            Text(snapshot.powerLabel)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(foregroundColor)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .frame(height: 30)
                .padding(.horizontal, fullWidth ? 12 : 15)
                .background(
                    Capsule(style: .continuous)
                        .fill(backgroundFill)
                )
        }
        .buttonStyle(.plain)
        .widgetAccentable()
    }

    private var isActive: Bool {
        snapshot.isConnected || snapshot.isConnecting
    }

    private var foregroundColor: Color {
        if renderingMode != .fullColor { return .primary }
        if isActive { return .primary }
        return colorScheme == .dark ? Color(red: 0.07, green: 0.075, blue: 0.09) : .white
    }

    private var backgroundFill: Color {
        if renderingMode != .fullColor { return Color.primary.opacity(0.14) }
        if isActive {
            return Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08)
        }
        return colorScheme == .dark ? Color(red: 0.96, green: 0.96, blue: 0.97) : Color(red: 0.07, green: 0.075, blue: 0.09)
    }
}

private struct ServerRow: View {
    let server: WidgetSnapshot.ServerItem
    let isLiveConnected: Bool
    let showProtocol: Bool
    let showUnit: Bool
    let verticalPadding: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        WidgetActionLink(destination: WidgetCommand.connectURL(serverID: server.id)) {
            HStack(spacing: 7) {
                if !server.flag.isEmpty {
                    Text(server.flag)
                        .font(.system(size: showProtocol ? 13.5 : 13))
                } else {
                    Image(systemName: "server.rack")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                Text(server.name)
                    .font(.system(size: showProtocol ? 12.5 : 12,
                                  weight: server.isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if showProtocol, !server.protocolLabel.isEmpty {
                    Text(server.protocolLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .opacity(0.85)
                }

                if let ping = server.pingMs {
                    Text(showUnit ? "\(ping) ms" : "\(ping)")
                        .font(.system(size: showProtocol ? 11 : 10.5).monospacedDigit())
                        .foregroundStyle(pingForeground)
                        .frame(minWidth: showUnit ? 42 : 24, alignment: .trailing)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var pingForeground: Color {
        if isLiveConnected, renderingMode == .fullColor {
            return WidgetPalette.pingAccent(for: colorScheme)
        }
        return server.isSelected ? .primary.opacity(0.78) : .secondary.opacity(0.75)
    }
}

// MARK: - URL Actions

/// Deep links handled by `WidgetBridge.handleURL(_:)`. Using `Link` instead of
/// `Button(intent:)` avoids macOS `linkd` rejecting ad-hoc signed builds that
/// lack a Team ID (which drops AppIntent metadata silently).
private struct WidgetActionLink<Label: View>: View {
    let destination: URL?
    let label: () -> Label

    var body: some View {
        if let destination {
            Link(destination: destination, label: label)
        } else {
            // No displayed server means there is no connection to request.
            label().disabled(true).opacity(0.45)
        }
    }
}

private extension WidgetSnapshot {
    var powerLabel: String {
        if isConnected { return "Disconnect" }
        if isConnecting { return "Stop" }
        return "Connect"
    }
}
