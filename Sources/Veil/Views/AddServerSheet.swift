import SwiftUI
import UniformTypeIdentifiers

/// The single "add something" sheet.
///
/// There is deliberately no subscription-vs-link choice: the user pastes,
/// scans or imports whatever they have and `AddInputClassifier` works out
/// which it is. The sheet reports what it found and does the right thing.
struct AddServerSheet: View {
    @Environment(ServerStore.self) private var store
    @Environment(Loc.self) private var loc
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    @State private var nameText = ""
    @State private var isLoading = false
    @State private var separateID = true
    @State private var sendID = true
    @State private var pendingID = DeviceID.shortened(UUID().uuidString)
    @State private var importTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var redirectReview: RedirectReview?
    @State private var showScanner = false
    @State private var requestAs: SubscriptionRequestProfile = .automatic
    @State private var httpRoleOverride: HTTPInputRole?
    @FocusState private var editorFocused: Bool

    /// Permissions granted in this sheet belong to the exact input and
    /// subscription the user reviewed. Never carry them to an edited link.
    private struct ImportSnapshot: Equatable, Sendable {
        let input: String
        let url: String
        let sourceID: UUID?
        let saved: [String]

        @MainActor
        func matches(_ text: String, in store: ServerStore) -> Bool {
            guard text.utf8.elementsEqual(input.utf8) else { return false }
            let source = store.subscriptions.first { $0.url == url }
            guard source?.id == sourceID, (source?.trustedRedirectOrigins ?? []) == saved else { return false }
            return source == nil || source?.url?.utf8.elementsEqual(url.utf8) == true
        }
    }

    private struct RedirectReview: Equatable {
        let snapshot: ImportSnapshot
        let issue: SubscriptionRedirectIssue
        let approved: [String]

        var height: CGFloat {
            if case .approvalRequired = issue { return 196 }
            return 98
        }
    }

    init(subscriptionURL: String? = nil) {
        _text = State(initialValue: subscriptionURL ?? "")
        // A bare host with a port can otherwise be detected as an HTTP proxy.
        _httpRoleOverride = State(initialValue: subscriptionURL == nil ? nil : .subscription)
    }

    private var ambiguousHTTP: String? { AddInputClassifier.ambiguousHTTPURL(text) }
    private var autoInput: AddInput { AddInputClassifier.classify(text) }
    private var input: AddInput {
        AddInputClassifier.classify(text, httpPreference: httpRoleOverride)
    }
    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var httpRoleBinding: Binding<HTTPInputRole> {
        Binding(
            get: {
                if let httpRoleOverride { return httpRoleOverride }
                if case .servers = autoInput { return .proxy }
                return .subscription
            },
            set: {
                redirectReview = nil
                httpRoleOverride = $0
                errorMessage = nil
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(loc("Add"))
                        .font(.headline)
                    Text(loc("Paste a link, subscription URL or config"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    sheetIconButton(systemImage: "qrcode", title: loc("From image…")) {
                        importFromImage()
                    }
                    sheetIconButton(systemImage: "camera", title: loc("Scan camera")) {
                        showScanner = true
                    }
                }
                .disabled(isLoading)
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .focused($editorFocused)
                    .padding(8)
                    .frame(minHeight: redirectReview == nil ? 124 : 82, maxHeight: redirectReview == nil ? 180 : 90)
                    .onChange(of: text) { _, _ in
                        importTask?.cancel()
                        redirectReview = nil
                        pendingID = DeviceID.shortened(UUID().uuidString)
                        httpRoleOverride = nil
                        errorMessage = nil
                    }

                if text.isEmpty {
                    Text(loc("vless:// · vmess:// · trojan:// · ss:// · wireguard:// · socks5:// · http:// · https://…/sub"))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
            .disabled(isLoading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        editorFocused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.10),
                        lineWidth: editorFocused ? 1 : 0.5
                    )
                    .allowsHitTesting(false)
            )

            if ambiguousHTTP != nil {
                Picker("", selection: httpRoleBinding) {
                    Text(loc("Subscription")).tag(HTTPInputRole.subscription)
                    Text(loc("Proxy")).tag(HTTPInputRole.proxy)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(isLoading)
            }

            if case .subscription(let url) = input {
                let scheme = SubscriptionFetcher.subscriptionURL(url)?.scheme?.lowercased()
                if scheme == "http" {
                    PlainHTTPSubscriptionNotice()
                } else if scheme == "https" {
                    deviceControls(for: url)
                }
                HStack(spacing: 8) {
                    TextField(loc("Name (optional)"), text: $nameText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        )
                    if scheme == "https" {
                        // Custom stays on the Sources page, next to the field it needs.
                        Picker(loc("Request as"), selection: $requestAs) {
                            ForEach(SubscriptionRequestProfile.allCases.filter { $0 != .custom }) { option in
                                Text(loc(option.label)).tag(option)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                .disabled(isLoading)
            }

            if let review = redirectReview {
                ScrollView {
                    SubscriptionRedirectNotice(issue: review.issue) {
                        startImport(approving: review)
                    }
                    .disabled(isLoading)
                }
                .frame(height: review.height)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if !isEmpty {
                    detectionLine
                }
                Spacer()
                if isLoading {
                    ProgressView().controlSize(.small)
                }
                Button(loc("Cancel")) { importTask?.cancel(); dismiss() }
                    .buttonBorderShape(.capsule)
                    .glassButton()
                Button(loc("Add")) { startImport() }
                    .buttonBorderShape(.capsule)
                    .glassProminentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(input == .unrecognized || isLoading || redirectReview != nil)
            }
        }
        .padding(18)
        .frame(width: 460)
        .onAppear { editorFocused = true; sendID = store.settings.sendHwid }
        .onDisappear {
            importTask?.cancel()
            redirectReview = nil
        }
        .sheet(isPresented: $showScanner) {
            ScannerSheet { scanned in
                append(scanned)
                showScanner = false
            }
        }
    }

    @ViewBuilder
    private func deviceControls(for url: String) -> some View {
        let existing = store.subscriptions.first { $0.url == url }
        let sendsID = existing?.sendsDeviceID(global: store.settings.sendHwid) ?? sendID
        Text(loc("The provider receives your Mac model, OS version and User-Agent."))
            .font(.caption).foregroundStyle(.secondary)
        if existing == nil {
            Group {
                Toggle(loc("Send HWID with subscription requests"), isOn: $sendID)
                if sendID {
                    Toggle(loc("Use a separate ID for this subscription"), isOn: $separateID)
                }
            }
            .disabled(isLoading)
        } else {
            Text(loc(sendsID ? "The current device ID will be sent." : "No device ID will be sent."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func sheetIconButton(
        systemImage: String,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 26)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    /// Live feedback so the user can see the app understood the paste before
    /// committing to it.
    @ViewBuilder
    private var detectionLine: some View {
        switch input {
        case .servers(let servers, _):
            // Never interpolate a count into a translated noun — plural forms
            // differ per language. "Label: N" reads correctly everywhere.
            Label(servers.count == 1
                  ? "\(loc("Server")): \(servers[0].name)"
                  : "\(loc("Servers found")): \(servers.count)",
                  systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(.green)
                .lineLimit(1)
        case .subscription(let url):
            let origin = URL(string: url).flatMap(SubscriptionFetcher.origin)
            Label("\(loc("Subscription")) · \(origin ?? "—")",
                  systemImage: "arrow.down.circle")
                .font(.caption).foregroundStyle(.green)
                .lineLimit(1)
        case .unrecognized:
            Label(loc("Not a link or subscription URL"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .lineLimit(1)
        }
    }

    /// Appends a scanned/decoded payload to the text box (newline-separated).
    private func append(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorMessage = nil
        text += text.isEmpty ? trimmed : "\n" + trimmed
    }

    /// Opens an image file and decodes a QR-code link from it.
    private func importFromImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let payload = QRCode.decode(fileURL: url) else {
            errorMessage = loc("No QR code found in that image.")
            return
        }
        append(payload)
    }

    private func startImport(approving review: RedirectReview? = nil) {
        guard !isLoading, redirectReview == review else { return }
        errorMessage = nil
        isLoading = true
        importTask = Task { @MainActor in
            defer {
                isLoading = false
                importTask = nil
            }
            guard !Task.isCancelled else { return }
            await commit(approving: review)
        }
    }

    private func commit(approving review: RedirectReview?) async {
        redirectReview = nil
        if let review {
            guard review.snapshot.matches(text, in: store),
                  case .subscription(let url) = input,
                  url.utf8.elementsEqual(review.snapshot.url.utf8) else {
                errorMessage = loc("The subscription changed. Try again.")
                return
            }
        }
        switch input {
        case .servers(let servers, let groups):
            store.addManualServers(servers, groups: groups)
            dismiss()

        case .subscription(let url):
            guard let validated = SubscriptionFetcher.subscriptionURL(url) else {
                errorMessage = loc.northwake("Invalid subscription address.", "Некорректный адрес подписки.")
                return
            }
            let secure = validated.scheme?.lowercased() == "https"
            let existing = store.subscriptions.first { $0.url == url }
            let snapshot = ImportSnapshot(input: text, url: url, sourceID: existing?.id,
                                          saved: existing?.trustedRedirectOrigins ?? [])
            let sendsID = secure && (existing?.sendsDeviceID(global: store.settings.sendHwid) ?? sendID)
            let profile: SubscriptionRequestProfile = secure ? requestAs : .automatic
            let agent = secure ? (profile.presetUserAgent ?? store.settings.userAgentOverride) : nil
            let sourceAgent = existing?.requestUserAgent(global: store.settings.userAgentOverride)
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak store, editor = $text] in
                guard !Task.isCancelled, let store, snapshot.matches(editor.wrappedValue, in: store) else {
                    return false
                }
                guard secure else { return true }
                guard (profile.presetUserAgent ?? store.settings.userAgentOverride) == agent else { return false }
                guard let id = snapshot.sourceID else { return true }
                guard let source = store.subscriptions.first(where: { $0.id == id }) else { return false }
                return source.sendsDeviceID(global: store.settings.sendHwid) == sendsID
                    && source.requestUserAgent(global: store.settings.userAgentOverride) == sourceAgent
            }
            guard isCurrent() else {
                errorMessage = loc("The subscription changed. Try again.")
                return
            }
            var approved = review?.approved ?? []
            if let review {
                guard case .approvalRequired(let origin, let destination) = review.issue,
                      URL(string: url).flatMap(SubscriptionFetcher.origin) == origin,
                      destination.hasPrefix("https://"), SubscriptionRedirectNotice.isOrigin(destination),
                      destination != origin, !snapshot.saved.contains(destination), !approved.contains(destination) else {
                    errorMessage = loc("The subscription changed. Try again.")
                    return
                }
                approved.append(destination)
            }
            let allowed = snapshot.saved + approved
            do {
                let unique = existing == nil && sendsID && separateID
                let identifier = unique ? pendingID : (sendsID ? DeviceID.hwid(for: existing?.id) : nil)
                let requestedName = nameText
                let result = try await SubscriptionFetcher.fetch(
                    url,
                    hwid: identifier,
                    userAgent: agent,
                    trustedRedirectOrigins: allowed,
                    isCurrent: isCurrent)
                guard !Task.isCancelled else { return }
                guard isCurrent() else {
                    errorMessage = loc("The subscription changed. Try again.")
                    return
                }
                guard !result.servers.isEmpty else {
                    errorMessage = loc("The subscription returned no servers.")
                    return
                }
                let name = requestedName.isEmpty
                    ? (result.profileTitle ?? URL(string: url)?.host ?? loc("Subscription"))
                    : requestedName
                guard let id = store.addOrUpdateSubscription(
                    name: name, url: url, servers: result.servers,
                    groups: result.payload.groups, metadata: result.metadata,
                    format: result.payload.format, skipped: result.payload.skipped,
                    updating: existing?.id
                ) else { return }
                if unique, let identifier { DeviceID.setManual(identifier, for: id) }
                let global = store.settings.sendHwid
                store.mutateSubscription(id: id) { source in
                    if !approved.isEmpty, (source.trustedRedirectOrigins ?? []) == snapshot.saved {
                        source.trustedRedirectOrigins = allowed
                    }
                    // Preserve old HTTP profile preferences without creating an
                    // identifier or saving hidden controls from a previous URL.
                    guard secure else {
                        if existing == nil { source.sendHWID = false }
                        return
                    }
                    if profile != .automatic { source.requestAs = profile }
                    if existing == nil {
                        source.sendHWID = sendsID == global ? nil : sendsID
                    }
                    if result.metadata.hwidStatus == .notSupported { source.sendHWID = false }
                }
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                guard isCurrent() else {
                    errorMessage = loc("The subscription changed. Try again.")
                    return
                }
                if let issue = error as? SubscriptionRedirectIssue {
                    redirectReview = RedirectReview(snapshot: snapshot, issue: issue, approved: approved)
                } else if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    errorMessage = importFailure(error)
                }
            }

        case .unrecognized:
            errorMessage = loc("Not a link or subscription URL")
        }
    }

    /// Network and decoding errors can carry the full private URL.
    private func importFailure(_ error: Error) -> String {
        switch error {
        case SubscriptionFetcher.FetchError.maxDevicesReached:
            return loc.northwake("This subscription has reached its device limit.",
                                 "Достигнут лимит устройств для этой подписки.")
        case SubscriptionFetcher.FetchError.httpStatus(let status):
            return loc.northwake("The provider returned HTTP \(status).", "Провайдер вернул HTTP \(status).")
        case SubscriptionFetcher.FetchError.tooLarge:
            return loc.northwake("The subscription file is too large.", "Файл подписки слишком большой.")
        case SubscriptionFetcher.FetchError.undecodableBody:
            return loc.northwake("Could not read the subscription format.", "Не удалось распознать формат подписки.")
        default:
            return loc.northwake("Could not load the subscription. Check the link and connection.",
                                 "Не удалось загрузить подписку. Проверьте ссылку и подключение.")
        }
    }
}

struct PlainHTTPSubscriptionNotice: View {
    @Environment(Loc.self) private var loc

    var body: some View {
        Label(loc.northwake(
            "HTTP exposes the subscription key in transit. Use HTTPS if available. Northwake omits device details, HWID and custom User-Agent headers.",
            "По HTTP ключ подписки передаётся без шифрования. По возможности используйте HTTPS. Northwake не отправляет данные устройства, HWID и ваш User-Agent."),
              systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A small sheet wrapping the live camera scanner.
struct ScannerSheet: View {
    @Environment(Loc.self) private var loc
    @Environment(\.dismiss) private var dismiss
    var onScan: (String) -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(loc("Point the camera at a QR code")).font(.headline)
            CameraScannerView { value in onScan(value) }
                .frame(width: 360, height: 270)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Button(loc("Cancel")) { dismiss() }
                .buttonBorderShape(.capsule)
                .glassButton()
        }
        .padding(16)
        .frame(width: 400)
    }
}
