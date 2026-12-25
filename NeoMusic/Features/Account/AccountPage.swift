import SwiftUI
import UIKit

enum AccountRoute: Hashable {
    case settings, login, quality, cache, tabs, developerMessage, checkUpdates
}

struct AccountPage: View {
    let account: NeteaseAccount
    private let authenticationEnabled: Bool
    private let tabOrderDefaults: UserDefaults
    private let onLoginCompleted: (() -> Void)?
    private let startsInLogin: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(PlaylistLibrary.self) private var playlistLibrary: PlaylistLibrary?
    @Environment(PlayerLyricsController.self) private var lyricsController: PlayerLyricsController?
    @AppStorage(AppDefaultsKey.immersiveModeEnabled) private var immersiveModeEnabled = false
    @AppStorage(AppDefaultsKey.amllLyricsEnabled) private var amllLyricsEnabled = false
    @AppStorage(AppTabOrder.storageKey) private var storedTabOrder = AppTabOrder.defaultRaw
    @AppStorage(AppTabOrder.hiddenKey) private var storedTabHidden: String?
    @State private var path: [AccountRoute]

    init(account: NeteaseAccount, initialRoute: AccountRoute? = nil, authenticationEnabled: Bool = true,
         tabOrderDefaults: UserDefaults = .standard, onLoginCompleted: (() -> Void)? = nil) {
        self.account = account
        self.authenticationEnabled = authenticationEnabled
        self.tabOrderDefaults = tabOrderDefaults
        self.onLoginCompleted = onLoginCompleted
        let route = initialRoute == .login && !authenticationEnabled ? nil : initialRoute
        self.startsInLogin = route == .login
        _storedTabOrder = AppStorage(wrappedValue: AppTabOrder.defaultRaw, AppTabOrder.storageKey, store: tabOrderDefaults)
        _storedTabHidden = AppStorage(AppTabOrder.hiddenKey, store: tabOrderDefaults)
        _path = State(initialValue: route.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: account.profile == nil ? AccountRoute.login : .settings) {
                        SettingsAccountCard(account: account)
                    }
                    .allowsHitTesting(authenticationEnabled || account.profile != nil)
                    .accessibilityIdentifier("account.identity")
                } footer: {
                    AccountValidationStatus(account: account) {
                        if authenticationEnabled { path.append(.login) }
                    }
                }

                if let music = account.music {
                    Section("播放与音频") {
                        NavigationLink(value: AccountRoute.quality) {
                            SettingsRowLabel(
                                title: "音质与音效",
                                systemImage: "waveform",
                                detail: music.playbackQuality.title
                            )
                        }
                        .accessibilityIdentifier("account.quality")

                        NavigationLink(value: AccountRoute.cache) {
                            SettingsRowLabel(
                                title: "存储与缓存",
                                systemImage: "internaldrive",
                                detail: storageSummary(cache: music.streamCache, downloads: account.downloads)
                            )
                        }
                        .accessibilityIdentifier("account.cache")
                    }
                }

                Section {
                    Toggle(isOn: $amllLyricsEnabled) {
                        SettingsRowLabel(
                            title: "AMLL 逐词歌词库",
                            systemImage: "quote.bubble"
                        )
                    }
                    .accessibilityIdentifier("account.amllLyrics")
                } header: {
                    Text("歌词")
                } footer: {
                    Text("开启后优先使用网易云官方逐词歌词；未提供时自动从开源 AMLL 词库匹配逐词歌词，未命中则回退普通歌词。")
                }

                Section {
                    NavigationLink(value: AccountRoute.tabs) {
                        SettingsRowLabel(
                            title: "标签页",
                            systemImage: "square.grid.2x2",
                            detail: "\(displayedTabCount) 个标签"
                        )
                    }
                    .accessibilityIdentifier("account.tabs")

                    Toggle(isOn: $immersiveModeEnabled) {
                        SettingsRowLabel(
                            title: "沉浸模式",
                            systemImage: "sparkles"
                        )
                    }
                    .accessibilityIdentifier("account.immersiveMode")
                } header: {
                    Text("外观与导航")
                } footer: {
                    Text(immersiveModeDescription)
                }

                Section {
                    NavigationLink(value: AccountRoute.developerMessage) {
                        SettingsRowLabel(
                            title: "开发者留言板",
                            systemImage: "text.bubble"
                        )
                    }
                    .accessibilityIdentifier("account.developerMessage")

                    NavigationLink(value: AccountRoute.checkUpdates) {
                        SettingsRowLabel(
                            title: "检查更新",
                            systemImage: "arrow.down.app",
                            detail: "v\(Bundle.main.neoMusicShortVersion)"
                        )
                    }
                    .accessibilityIdentifier("account.checkUpdates")

                    AccountDiagnosticsExportRow(account: account)
                } header: {
                    Text("关于与支持")
                } footer: {
                    Text("诊断日志仅含最近 15 分钟的脱敏运行记录。")
                }

                #if DEBUG
                Section("调试工具") {
                    AccountHomeBlocksProbeRow(account: account)
                }
                #endif
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭", systemImage: "xmark", role: .close) { dismiss() }
                        .accessibilityIdentifier("account.close")
                }
            }
            .navigationDestination(for: AccountRoute.self) { route in
                switch route {
                case .quality:
                    if let music = account.music { MusicQualitySettingsPage(music: music, downloads: account.downloads) }
                case .cache:
                    if let music = account.music {
                        PlaybackCacheSettingsPage(cache: music.streamCache, downloads: account.downloads)
                    }
                case .settings:
                    AccountSettingsPage(account: account, authenticationEnabled: authenticationEnabled)
                case .tabs:
                    TabOrderPage(defaults: tabOrderDefaults)
                case .developerMessage:
                    DeveloperMessagePage()
                case .checkUpdates:
                    AppUpdatePage()
                case .login:
                    if authenticationEnabled {
                        NeteaseLoginPage(
                            account: account,
                            onClose: startsInLogin && path == [.login] ? { dismiss() } : nil
                        ) {
                            if let onLoginCompleted { onLoginCompleted() }
                            else if startsInLogin { dismiss() }
                            else { path.removeAll() }
                        }
                    }
                }
            }
            .accessibilityIdentifier("account.page")
        }
        .modifier(MusicQualityFeedback(isVisible: path.contains(.quality)))
        .onAppear {
            AppLogger.navigation.notice("nav.account.open")
        }
        .task(id: account.music?.sessionRevision) {
            async let refreshCache: Void = account.music?.streamCache.refreshUsage() ?? ()
            async let refreshDownloads: Void = account.downloads?.refreshDownloadedStorage() ?? ()
            _ = await (refreshCache, refreshDownloads)
        }
        .onChange(of: path) { _, current in
            if !authenticationEnabled, current.contains(.login) {
                path.removeAll { $0 == .login }
                return
            }
            let destination = current.last.map(Self.diagnosticRouteName) ?? "root"
            AppLogger.navigation.notice("nav.account.route page=\(destination, privacy: .public)")
        }
        .onChange(of: account.profile?.userID) { previous, current in
            if previous != nil, current == nil, path.last != .login { path.removeAll() }
        }
        .onChange(of: amllLyricsEnabled) { _, _ in
            Task { await lyricsController?.invalidateRemoteLyrics() }
        }
    }

    private var immersiveModeDescription: String {
        if horizontalSizeClass == .regular {
            return "全屏播放器与锁屏展示沉浸式封面。"
        }
        return "专辑、歌单、播放器与锁屏展示全屏封面。"
    }

    private var displayedTabCount: Int {
        let playlistIDs = (playlistLibrary?.playlists ?? []).compactMap { item -> String? in
            guard !item.isSystem, !item.isDownloadedSnapshot, !item.id.isEmpty, !item.id.contains(",") else { return nil }
            return item.id
        }
        return AppTabOrder.visible(order: storedTabOrder, hidden: storedTabHidden, playlists: playlistIDs).count + 1
    }

    private func storageSummary(cache: OnlineAudioCacheStore, downloads: NeteaseDownloadStore?) -> String {
        let total = cache.cachedBytes + (downloads?.downloadedStorage.totalBytes ?? 0)
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    private static func diagnosticRouteName(_ route: AccountRoute) -> String {
        switch route {
        case .settings: "settings"
        case .login: "login"
        case .quality: "quality"
        case .cache: "cache"
        case .tabs: "tabs"
        case .developerMessage: "developer_message"
        case .checkUpdates: "check_updates"
        }
    }
}

private struct SettingsRowIcon: View {
    let systemImage: String
    @ScaledMetric(relativeTo: .body) private var width = 24.0

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 18, weight: .regular))
            .foregroundStyle(.primary)
            .frame(width: width, alignment: .center)
            .accessibilityHidden(true)
    }
}

private struct SettingsRowLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    var detail: String? = nil
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        HStack(spacing: 12) {
            SettingsRowIcon(systemImage: systemImage)
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            } else {
                Text(title)
                    .foregroundStyle(.primary)
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                if let detail {
                    Spacer(minLength: 8)
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

private struct SettingsAccountCard: View {
    let account: NeteaseAccount
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        HStack(spacing: 14) {
            AccountAvatar(account: account, size: 56)
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(primaryTitle)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(textSize.isAccessibilitySize ? 2 : 1)

                HStack(spacing: 5) {
                    Image("AccountBrandIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 14, height: 14)
                        .clipShape(.rect(cornerRadius: 3))
                        .accessibilityHidden(true)

                    Text(subtitleText)
                        .font(.footnote)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(textSize.isAccessibilitySize ? 2 : 1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }

    private var primaryTitle: String {
        if let nickname = account.profile?.nickname {
            return nickname
        }
        return account.validationState == .requiresLogin ? "重新登录网易云音乐" : "登录网易云音乐"
    }

    private var subtitleText: String {
        if account.profile != nil {
            switch account.validationState {
            case .valid: return "网易云音乐 · 已登录"
            case .validating: return "网易云音乐 · 正在验证…"
            case .unverified: return "网易云音乐 · 状态未验证"
            case .requiresLogin: return "网易云音乐 · 需要重新登录"
            case .signedOut: return "网易云音乐"
            }
        }
        return "网易云音乐 · 同步歌单、喜爱与无损音质"
    }

    private var subtitleColor: Color {
        account.validationState == .requiresLogin ? .orange : .secondary
    }
}

private struct AccountDiagnosticsExportRow: View {
    let account: NeteaseAccount
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var isCollecting = false
    @State private var isPresentingShareSheet = false
    @State private var exportFailed = false
    @State private var shareSource = DiagnosticsShareSource()

    var body: some View {
        Button {
            isCollecting = true
        } label: {
            HStack(spacing: 12) {
                SettingsRowIcon(systemImage: "doc.text.magnifyingglass")
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导出诊断日志")
                            .foregroundStyle(.primary)
                        if isCollecting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("最近 15 分钟")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    Spacer(minLength: 0)
                } else {
                    Text("导出诊断日志")
                        .foregroundStyle(.primary)
                        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                    Spacer(minLength: 8)
                    if isCollecting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("最近 15 分钟")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .background { DiagnosticsShareAnchor(source: shareSource) }
        .disabled(isCollecting || isPresentingShareSheet)
        .accessibilityIdentifier("account.exportDiagnostics")
        .task(id: isCollecting) {
            guard isCollecting else { return }
            defer { if isCollecting { isCollecting = false } }
            guard !Task.isCancelled else { return }
            let environment = makeEnvironment()
            do {
                let fileURL = try await DiagnosticsLogExporter.writeTemporaryReport(environment: environment)
                if Task.isCancelled {
                    DiagnosticsLogExporter.removeTemporaryReport(at: fileURL)
                    return
                }
                isCollecting = false
                isPresentingShareSheet = true
                let presented = shareSource.share(fileURL) {
                    DiagnosticsLogExporter.removeTemporaryReport(at: fileURL)
                    isPresentingShareSheet = false
                }
                if !presented {
                    DiagnosticsLogExporter.removeTemporaryReport(at: fileURL)
                    isPresentingShareSheet = false
                    exportFailed = true
                }
            } catch is CancellationError {
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                return
            } catch {
                guard !Task.isCancelled else { return }
                exportFailed = true
            }
        }
        .alert("无法导出诊断日志", isPresented: $exportFailed) {
            Button("好", role: .cancel) {}
        }
    }

    private func makeEnvironment() -> DiagnosticsLogExporter.Environment {
        let rawBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let buildNumber = rawBuild.isEmpty ? "unknown" : rawBuild
        #if DEBUG
        let buildConfiguration = "debug"
        #else
        let buildConfiguration = "release"
        #endif
        let device = UIDevice.current
        let idiom: String = switch device.userInterfaceIdiom {
        case .phone: "phone"
        case .pad: "pad"
        default: "other"
        }
        let networkStatus: String = if let music = account.music {
            music.isOffline ? "offline" : (music.isCellular ? "cellular" : "wifi")
        } else {
            "unknown"
        }
        let accountState: String = switch account.validationState {
        case .signedOut: "signed_out"
        case .validating: "validating"
        case .valid: "signed_in"
        case .unverified: "unverified"
        case .requiresLogin: "requires_login"
        }
        return DiagnosticsLogExporter.Environment(
            appVersion: Bundle.main.neoMusicShortVersion,
            buildNumber: buildNumber,
            buildConfiguration: buildConfiguration,
            osVersion: "\(device.systemName) \(device.systemVersion)",
            deviceModel: DiagnosticsLogExporter.Environment.hardwareModel(),
            deviceIdiom: idiom,
            networkStatus: networkStatus,
            accountState: accountState,
            wifiQuality: account.music?.wifiQuality.rawValue,
            cellularQuality: account.music?.cellularQuality.rawValue,
            downloadQuality: account.downloads?.quality.rawValue,
            downloadAllowsCellular: account.downloads?.allowsCellular,
            immersiveMode: UserDefaults.standard.bool(forKey: AppDefaultsKey.immersiveModeEnabled),
            autoMixEnabled: UserDefaults.standard.bool(forKey: AppDefaultsKey.autoMixEnabled)
        )
    }
}

@MainActor
private final class DiagnosticsShareSource {
    weak var view: UIView?

    func share(_ fileURL: URL, onDismiss: @escaping @MainActor () -> Void) -> Bool {
        guard let view, let presenter = Self.topPresenter(for: view),
              presenter.presentedViewController == nil else { return false }
        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in onDismiss() }
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = view.bounds
            popover.permittedArrowDirections = [.up, .down]
        }
        presenter.present(activity, animated: true)
        return true
    }

    private static func topPresenter(for view: UIView) -> UIViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController {
                var top = controller
                while let presented = top.presentedViewController, !presented.isBeingDismissed {
                    top = presented
                }
                return top
            }
            responder = current.next
        }
        return nil
    }
}

private struct DiagnosticsShareAnchor: UIViewRepresentable {
    let source: DiagnosticsShareSource

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        source.view = view
    }
}

#if DEBUG

private struct AccountHomeBlocksProbeRow: View {
    let account: NeteaseAccount
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            SettingsRowLabel(
                title: "查看主页接口原始板块",
                systemImage: "list.bullet.rectangle.portrait"
            )
        }
        .sheet(isPresented: $isPresented) {
            AccountHomeBlocksProbeSheet(account: account)
        }
    }
}

private struct AccountHomeBlocksProbeSheet: View {
    let account: NeteaseAccount
    @Environment(\.dismiss) private var dismiss
    @State private var reportText = ""
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var reloadToken = 0
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && reportText.isEmpty {
                    ProgressView("正在拉取主页接口原始板块…")
                } else if let errorMessage, reportText.isEmpty {
                    ContentUnavailableView {
                        Label("拉取失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试") { reloadToken += 1 }
                    }
                } else {
                    ScrollView {
                        Text(reportText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            }
            .navigationTitle("主页原始板块列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = reportText
                        copied = true
                    }
                    .disabled(reportText.isEmpty)
                    Button("刷新", systemImage: "arrow.clockwise") {
                        copied = false
                        reloadToken += 1
                    }
                    .disabled(isLoading)
                }
            }
            .task(id: reloadToken) {
                guard !Task.isCancelled else { return }
                let activeToken = reloadToken
                isLoading = true
                defer { if reloadToken == activeToken { isLoading = false } }
                errorMessage = nil
                guard let home = account.home else {
                    errorMessage = "主页服务尚未初始化。"
                    return
                }
                do {
                    let report = try await home.rawFeedDiagnosticReport()
                    guard !Task.isCancelled, reloadToken == activeToken else { return }
                    reportText = report
                } catch is CancellationError {
                    return
                } catch let urlError as URLError where urlError.code == .cancelled {
                    return
                } catch {
                    guard !Task.isCancelled, reloadToken == activeToken else { return }
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
#endif

private struct AccountSettingsPage: View {
    let account: NeteaseAccount
    let authenticationEnabled: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var confirmsLogout = false
    @State private var logoutError: String?

    var body: some View {
        List {
            Section {
                detailRow("昵称", value: account.profile?.nickname ?? "")
                    .listRowInsets(rowInsets)
                detailRow("网易云 ID", value: account.profile.map { String($0.userID) } ?? "")
                    .listRowInsets(rowInsets)
            }

            Section {
                NavigationLink(value: AccountRoute.login) {
                    Text(account.validationState == .requiresLogin ? "重新登录" : "切换账号")
                        .foregroundStyle(.blue)
                        .frame(minHeight: 62, alignment: .leading)
                }
                .listRowInsets(rowInsets)
                .disabled(account.isLoggingOut)
                .allowsHitTesting(authenticationEnabled)
                .accessibilityIdentifier("account.switch")
            } footer: {
                AccountValidationStatus(account: account)
            }

            Section {
                Button(role: .destructive) { confirmsLogout = true } label: {
                    HStack {
                        Text(account.isLoggingOut ? "正在退出登录…" : "退出登录")
                        Spacer()
                        if account.isLoggingOut { ProgressView() }
                    }
                    .frame(minHeight: 62)
                }
                .listRowInsets(rowInsets)
                .disabled(account.isLoggingOut)
                .accessibilityIdentifier("account.logout")
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .listSectionSpacing(16)
        .navigationTitle("账户设置")
        .navigationBarTitleDisplayMode(.inline)
        .alert("", isPresented: $confirmsLogout) {
            Button("退出登录", role: .destructive) {
                Task {
                    do { try await account.logout() }
                    catch is CancellationError { }
                    catch { logoutError = error.localizedDescription }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出网易云音乐？退出后仍可使用本地音乐。")
        }
        .alert("退出未完成", isPresented: Binding(get: { logoutError != nil }, set: {
            if !$0 { logoutError = nil }
        })) {
            Button("好", role: .cancel) { logoutError = nil }
        } message: {
            Text(logoutError ?? "")
        }
        .accessibilityIdentifier("account.settings")
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
    }

    private func detailRow(_ title: LocalizedStringKey, value: String) -> some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout())
        return layout {
            Text(title)
            if !textSize.isAccessibilitySize { Spacer(minLength: 16) }
            Text(value).foregroundStyle(.secondary)
                .multilineTextAlignment(textSize.isAccessibilitySize ? .leading : .trailing)
        }
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}

private struct TabOrderPage: View {
    @Environment(PlaylistLibrary.self) private var playlistLibrary: PlaylistLibrary?
    @AppStorage(AppTabOrder.storageKey) private var storedOrder = AppTabOrder.defaultRaw
    @AppStorage(AppTabOrder.hiddenKey) private var storedHidden: String?
    private var playlistIDs: [String] {
        (playlistLibrary?.playlists ?? []).compactMap { item in
            guard !item.isSystem, !item.isDownloadedSnapshot, !item.id.isEmpty, !item.id.contains(",") else { return nil }
            return item.id
        }
    }
    private var order: [AppTab] { AppTabOrder.resolve(storedOrder, playlists: playlistIDs) }
    private var shown: [AppTab] { AppTabOrder.visible(order: storedOrder, hidden: storedHidden, playlists: playlistIDs) }
    private var hidden: Set<AppTab> { AppTabOrder.effectiveHidden(order: storedOrder, hidden: storedHidden, playlists: playlistIDs) }
    private var hiddenInOrder: [AppTab] { order.filter { hidden.contains($0) } }

    init(defaults: UserDefaults = .standard) {
        _storedOrder = AppStorage(wrappedValue: AppTabOrder.defaultRaw, AppTabOrder.storageKey, store: defaults)
        _storedHidden = AppStorage(AppTabOrder.hiddenKey, store: defaults)
    }

    var body: some View {
        let ids = playlistIDs
        let currentOrder = AppTabOrder.resolve(storedOrder, playlists: ids)
        let currentShown = AppTabOrder.visible(order: storedOrder, hidden: storedHidden, playlists: ids)
        let currentHidden = AppTabOrder.effectiveHidden(order: storedOrder, hidden: storedHidden, playlists: ids)
        let currentHiddenInOrder = currentOrder.filter { currentHidden.contains($0) }
        let canRemove = currentShown.count > 1
        let canAdd = currentShown.count < AppTabOrder.maxVisible
        let playlistTitles = Dictionary(uniqueKeysWithValues: (playlistLibrary?.playlists ?? []).map { ($0.id, $0.title) })
        func titleForTab(_ tab: AppTab) -> String {
            if case .playlist(let id) = tab { return playlistTitles[id] ?? "播放列表" }
            return tab.title
        }
        return Form {
            Section("显示的标签") {
                ForEach(currentShown) { tab in
                    HStack {
                        tabLabel(tab, title: titleForTab(tab))
                        Spacer()
                        Button { setHidden(tab, true) } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .disabled(!canRemove)
                        .accessibilityLabel("移除\(titleForTab(tab))")
                    }
                    .accessibilityIdentifier("tab-order.\(tab.rawValue)")
                }
                .onMove(perform: moveShown)
                tabLabel(.search, title: AppTab.search.title)
                    .foregroundStyle(.secondary)
                    .moveDisabled(true)
            }

            if !currentHiddenInOrder.isEmpty {
                Section("可添加的标签") {
                    ForEach(currentHiddenInOrder) { tab in
                        HStack {
                            tabLabel(tab, title: titleForTab(tab)).foregroundStyle(.secondary)
                            Spacer()
                            Button { setHidden(tab, false) } label: {
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canAdd)
                            .accessibilityLabel("添加\(titleForTab(tab))")
                        }
                        .moveDisabled(true)
                    }
                }
            }

            Section {
                Button("恢复默认") {
                    storedOrder = AppTabOrder.defaultRaw
                    storedHidden = AppTabOrder.raw(AppTabOrder.defaultHidden)
                }
                .disabled(currentShown == [.home, .library] && currentHidden.subtracting(ids.map(AppTab.playlist)) == AppTabOrder.defaultHidden)
            }
        }
        .environment(\.editMode, .constant(.active))
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .navigationTitle("标签页")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("account.tab-order")
    }

    private func moveShown(from source: IndexSet, to destination: Int) {
        let ids = playlistIDs
        let currentOrder = AppTabOrder.resolve(storedOrder, playlists: ids)
        let currentHidden = AppTabOrder.effectiveHidden(order: storedOrder, hidden: storedHidden, playlists: ids)
        var reordered = AppTabOrder.visible(order: storedOrder, hidden: storedHidden, playlists: ids)
        reordered.move(fromOffsets: source, toOffset: destination)
        var iterator = reordered.makeIterator()
        storedOrder = AppTabOrder.raw(currentOrder.map { tab in
            currentHidden.contains(tab) ? tab : (iterator.next() ?? tab)
        })
    }

    private func setHidden(_ tab: AppTab, _ isHidden: Bool) {
        var updated = hidden
        if isHidden { updated.insert(tab) } else { updated.remove(tab) }
        let current = order
        if case .playlist = tab, !isHidden { storedOrder = AppTabOrder.raw(current) }
        storedHidden = AppTabOrder.raw(current.filter(updated.contains))
    }

    private func tabLabel(_ tab: AppTab, title: String) -> some View {
        Label {
            Text(title)
        } icon: {
            if tab == .home {
                Image("HomeTabIcon").resizable().scaledToFit()
            } else {
                Image(systemName: tab.systemImage)
            }
        }
    }
}

private struct AccountValidationStatus: View {
    let account: NeteaseAccount
    var login: (() -> Void)? = nil

    var body: some View {
        if hasContent {
            VStack(alignment: .leading, spacing: 8) {
                if account.validationState == .validating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在验证账户…")
                    }
                }
                if let error = account.error {
                    AccountErrorMessage(message: error, technicalDetails: account.errorTechnicalDetails)
                }
                if account.validationState == .unverified {
                    Button("重新验证") { Task { await account.revalidate() } }
                        .foregroundStyle(.tint)
                } else if account.validationState == .requiresLogin, let login {
                    Button("重新登录", action: login)
                        .foregroundStyle(.tint)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        }
    }

    private var hasContent: Bool {
        account.validationState == .validating || account.error != nil ||
        account.validationState == .unverified ||
        (account.validationState == .requiresLogin && login != nil)
    }
}

struct AccountErrorMessage: View {
    let message: String
    let technicalDetails: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
            if let technicalDetails {
                DisclosureGroup("技术详情") {
                    Text(technicalDetails)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(.secondary)
            }
        }
    }
}

#if DEBUG
#Preview("账户验证错误") {
    List {
        Section {
            Label("网易云账户", systemImage: "person.crop.circle")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                AccountErrorMessage(message: NeteaseAccountError.keychain(-34018).localizedDescription,
                                    technicalDetails: NeteaseAccountError.keychain(-34018).technicalDetails)
                Button("重新验证") {}.foregroundStyle(.tint)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }
    .listStyle(.insetGrouped)
}
#endif
