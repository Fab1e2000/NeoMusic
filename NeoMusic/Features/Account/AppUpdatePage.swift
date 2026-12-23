import SwiftUI
import UIKit

struct AppUpdatePage: View {
    private enum LoadState {
        case idle
        case checking
        case loaded(AppUpdateCheckResult)
        case failed(String)
    }

    @Environment(\.openURL) private var openURL
    @State private var state: LoadState = .idle
    @State private var copiedSourceURL = false
    @State private var showsSideStoreFallbackAlert = false

    private var currentVersion: String {
        Bundle.main.neoMusicShortVersion
    }

    var body: some View {
        List {
            switch state {
            case .idle, .checking:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在检查新版本…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 28)
                }

            case .loaded(.updateAvailable(let current, let latest)):
                headerSection(
                    title: "发现新版本 v\(latest.version)",
                    subtitle: updateSubtitle(currentVersion: current, latest: latest),
                    badgeColor: .accentColor
                )

                if !latest.releaseNotes.isEmpty {
                    Section("更新内容") {
                        Text(renderedNotes(latest.releaseNotes))
                            .font(.body)
                            .lineSpacing(5)
                            .padding(.vertical, 4)
                    }
                }

                Section {
                    Button {
                        openInSideStore()
                    } label: {
                        Label("在 SideStore 中打开更新", systemImage: "arrow.down.app")
                    }
                    .accessibilityIdentifier("update.openSideStore")

                    if let downloadURL = latest.downloadURL {
                        Button {
                            openURL(downloadURL)
                        } label: {
                            Label("下载安装包", systemImage: "arrow.down.circle")
                        }
                        .accessibilityIdentifier("update.downloadIPA")
                    }

                    Button {
                        openURL(latest.releasePageURL)
                    } label: {
                        Label("前往发布页", systemImage: "safari")
                    }
                    .accessibilityIdentifier("update.openReleasePage")
                }

                utilitySection

            case .loaded(.upToDate(let current, let latest)):
                headerSection(
                    title: "已是最新版本",
                    subtitle: "当前版本 v\(current)",
                    badgeColor: .secondary
                )

                if !latest.releaseNotes.isEmpty {
                    Section("当前版本说明") {
                        Text(renderedNotes(latest.releaseNotes))
                            .font(.body)
                            .lineSpacing(5)
                            .padding(.vertical, 4)
                    }
                }

                Section {
                    Button {
                        openInSideStore()
                    } label: {
                        Label("在 SideStore 中打开源", systemImage: "arrow.down.app")
                    }
                    .accessibilityIdentifier("update.openSideStore")

                    Button {
                        openURL(latest.releasePageURL)
                    } label: {
                        Label("前往发布页", systemImage: "safari")
                    }
                    .accessibilityIdentifier("update.openReleasePage")
                }

                utilitySection

            case .failed(let message):
                Section {
                    ContentUnavailableView {
                        Label("无法检查更新", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("重试") {
                            Task { await check() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }

                Section {
                    Button {
                        openURL(AppReleaseEndpoints.githubReleasesURL)
                    } label: {
                        Label("前往发布页", systemImage: "safari")
                    }
                }

                utilitySection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("检查更新")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await check()
        }
        .task {
            if case .idle = state {
                await check()
            }
        }
        .alert("未检测到 SideStore", isPresented: $showsSideStoreFallbackAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("已将 NeoMusic 的 SideStore 源地址复制到剪贴板，你可以打开 SideStore 后手动添加。")
        }
        .accessibilityIdentifier("account.checkUpdates.page")
    }

    private func headerSection(title: String, subtitle: String, badgeColor: Color) -> some View {
        Section {
            HStack(spacing: 14) {
                Image("NeoMusicAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 60, height: 60)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(badgeColor == .secondary ? .secondary : badgeColor)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
        }
    }

    private var utilitySection: some View {
        Section {
            Button {
                copySourceURL()
            } label: {
                HStack {
                    Label("复制 SideStore 源地址", systemImage: "doc.on.doc")
                    Spacer()
                    if copiedSourceURL {
                        Text("已复制")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("update.copySourceURL")

            Button {
                Task { await check() }
            } label: {
                Label("重新检查", systemImage: "arrow.clockwise")
            }
            .disabled(isChecking)
            .accessibilityIdentifier("update.recheck")
        } footer: {
            Text("更新源：\(AppReleaseEndpoints.sideStoreSourceURL.absoluteString)")
        }
    }

    @State private var checkToken = UUID()
    @State private var lastSettledState: LoadState?

    private static let cancelledMessage = "已取消检查，下拉或点按重新检查。"

    private var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    private func check() async {
        switch state {
        case .loaded, .failed:
            lastSettledState = state
        case .idle, .checking:
            break
        }
        guard !Task.isCancelled else {
            if case .idle = state {
                state = lastSettledState ?? .failed(Self.cancelledMessage)
            }
            return
        }
        let token = UUID()
        checkToken = token
        state = .checking
        defer {
            if checkToken == token, case .checking = state {
                state = lastSettledState ?? .failed(Self.cancelledMessage)
            }
        }
        do {
            let result = try await AppReleaseService.checkForUpdates(currentVersion: currentVersion)
            guard !Task.isCancelled, checkToken == token else { return }
            let loaded: LoadState = .loaded(result)
            lastSettledState = loaded
            state = loaded
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, checkToken == token else { return }
            let failed: LoadState = .failed(error.localizedDescription)
            lastSettledState = failed
            state = failed
        }
    }

    private func openInSideStore() {
        UIApplication.shared.open(AppReleaseEndpoints.sideStoreImportURL) { success in
            guard !success else { return }
            UIPasteboard.general.string = AppReleaseEndpoints.sideStoreSourceURL.absoluteString
            copiedSourceURL = true
            showsSideStoreFallbackAlert = true
        }
    }

    private func copySourceURL() {
        UIPasteboard.general.string = AppReleaseEndpoints.sideStoreSourceURL.absoluteString
        copiedSourceURL = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedSourceURL = false
        }
    }

    private func updateSubtitle(currentVersion: String, latest: AppUpdateInfo) -> String {
        var parts = ["当前版本 v\(currentVersion)"]
        if let date = latest.formattedReleaseDate {
            parts.append(date)
        }
        if let size = latest.formattedFileSize {
            parts.append(size)
        }
        return parts.joined(separator: " · ")
    }

    private func renderedNotes(_ raw: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
    }
}
