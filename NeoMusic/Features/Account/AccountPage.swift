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
    @AppStorage(AppDefaultsKey.immersiveModeEnabled) private var immersiveModeEnabled = false
    @State private var path: [AccountRoute]

    init(account: NeteaseAccount, initialRoute: AccountRoute? = nil, authenticationEnabled: Bool = true,
         tabOrderDefaults: UserDefaults = .standard, onLoginCompleted: (() -> Void)? = nil) {
        self.account = account
        self.authenticationEnabled = authenticationEnabled
        self.tabOrderDefaults = tabOrderDefaults
        self.onLoginCompleted = onLoginCompleted
        let route = initialRoute == .login && !authenticationEnabled ? nil : initialRoute
        self.startsInLogin = route == .login
        _path = State(initialValue: route.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: navigationPath) {
            List {
                Section {
                    NavigationLink(value: account.profile == nil ? AccountRoute.login : .settings) {
                        HStack(spacing: 8) {
                            AccountAvatar(account: account, size: 55).accessibilityHidden(true)
                            Text(account.profile?.nickname ?? (account.validationState == .requiresLogin ? "重新登录网易云音乐" : "登录网易云音乐"))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 85)
                    }
                    .allowsHitTesting(authenticationEnabled || account.profile != nil)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .accessibilityIdentifier("account.identity")
                } footer: {
                    AccountValidationStatus(account: account) {
                        if authenticationEnabled { path.append(.login) }
                    }
                }
                if account.music != nil {
                    Section {
                        NavigationLink("音质", value: AccountRoute.quality)
                            .accessibilityIdentifier("account.quality")
                        NavigationLink("播放缓存", value: AccountRoute.cache)
                            .accessibilityIdentifier("account.cache")
                    }
                }
                Section {
                    NavigationLink("标签页", value: AccountRoute.tabs)
                        .accessibilityIdentifier("account.tabs")
                }
                Section {
                    Toggle("沉浸模式", isOn: $immersiveModeEnabled)
                        .accessibilityIdentifier("account.immersiveMode")
                } footer: {
                    Text("开启后，专辑、播放列表与播放器页面将展示铺满顶部的沉浸式封面（默认关闭）。")
                }
                Section {
                    NavigationLink("开发者留言板", value: AccountRoute.developerMessage)
                        .accessibilityIdentifier("account.developerMessage")
                    NavigationLink(value: AccountRoute.checkUpdates) {
                        HStack {
                            Text("检查更新")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("v\(Bundle.main.neoMusicShortVersion)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("account.checkUpdates")
                    AccountDiagnosticsExportRow(account: account)
                } footer: {
                    Text("导出最近 15 分钟的脱敏诊断日志用于排查问题，不包含登录凭证、手机号或歌名等隐私信息。")
                }
                #if DEBUG
                Section {
                    AccountHomeBlocksProbeRow(account: account)
                }
                #endif
            }
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 8) {
                        Image("AccountBrandIcon").resizable().scaledToFit().frame(width: 28, height: 28)
                            .accessibilityHidden(true)
                        Text("网易云账户").font(.body.weight(.semibold))
                    }
                    .fixedSize(horizontal: !textSize.isAccessibilitySize, vertical: false)
                    .padding(.leading, 8)
                }
                .sharedBackgroundVisibility(.hidden)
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
                    if let music = account.music { PlaybackCacheSettingsPage(cache: music.streamCache) }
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
        .presentationSizing(.page)
        .modifier(MusicQualityFeedback(isVisible: path.contains(.quality)))
        .onAppear {
            AppLogger.navigation.notice("nav.account.open")
        }
        .onChange(of: path) { _, current in
            let destination = current.last.map(Self.diagnosticRouteName) ?? "root"
            AppLogger.navigation.notice("nav.account.route page=\(destination, privacy: .public)")
        }
        .onChange(of: account.profile?.userID) { previous, current in
            if previous != nil, current == nil { path.removeAll() }
        }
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

    private var navigationPath: Binding<[AccountRoute]> {
        Binding(get: { path }, set: { proposed in
            if authenticationEnabled || !proposed.contains(.login) { path = proposed }
        })
    }
}

private struct AccountDiagnosticsExportRow: View {
    let account: NeteaseAccount
    @State private var isCollecting = false
    @State private var isPresentingShareSheet = false
    @State private var exportFailed = false
    @State private var shareSource = DiagnosticsShareSource()

    var body: some View {
        Button {
            isCollecting = true
        } label: {
            HStack {
                Text("导出诊断日志")
                    .foregroundStyle(.primary)
                Spacer()
                if isCollecting {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .background { DiagnosticsShareAnchor(source: shareSource) }
        .disabled(isCollecting || isPresentingShareSheet)
        .accessibilityIdentifier("account.exportDiagnostics")
        .task(id: isCollecting) {
            guard isCollecting else { return }
            defer { isCollecting = false }
            let environment = makeEnvironment()
            do {
                let fileURL = try await DiagnosticsLogExporter.writeTemporaryReport(environment: environment)
                if Task.isCancelled {
                    DiagnosticsLogExporter.removeTemporaryReport(at: fileURL)
                    return
                }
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
            } catch {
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
        Button("查看主页接口原始板块", systemImage: "list.bullet.rectangle.portrait") {
            isPresented = true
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
                isLoading = true
                errorMessage = nil
                defer { isLoading = false }
                guard let home = account.home else {
                    errorMessage = "主页服务尚未初始化。"
                    return
                }
                do {
                    reportText = try await home.rawFeedDiagnosticReport()
                } catch is CancellationError {
                } catch {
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
    @Environment(PlaylistLibrary.self) private var playlistLibrary
    @AppStorage(AppTabOrder.storageKey) private var storedOrder = AppTabOrder.defaultRaw
    @AppStorage(AppTabOrder.hiddenKey) private var storedHidden: String?
    private var playlistIDs: [String] {
        playlistLibrary.playlists.compactMap { item in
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
        let playlistTitles = Dictionary(uniqueKeysWithValues: playlistLibrary.playlists.map { ($0.id, $0.title) })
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
