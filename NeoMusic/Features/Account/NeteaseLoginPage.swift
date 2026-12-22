// Official-site authentication follows MeloX / NeoDizzy (GPL-3.0).
import SwiftUI
import WebKit

struct NeteaseLoginPage: View {
    let account: NeteaseAccount
    var onClose: (() -> Void)? = nil
    let completed: () -> Void
    @State private var browser = NeteaseLoginBrowser()
    @State private var loginTask: Task<Void, Never>?
    @State private var error: String?
    @State private var errorTechnicalDetails: String?
    @State private var pageError: String?
    @State private var loadID = 0
    @State private var checking = false

    var body: some View {
        VStack(spacing: 0) {
            if let pageError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(pageError).foregroundStyle(.red)
                    Button("重新加载") { loadID += 1 }
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            if let error {
                AccountErrorMessage(message: error, technicalDetails: errorTechnicalDetails)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .accessibilityIdentifier("account.login.error")
            }
            if browser.page.isLoading {
                ProgressView(value: browser.page.estimatedProgress)
                    .accessibilityLabel("正在加载网易云音乐官网")
            }
            WebView(browser.page)
        }
        .navigationTitle("登录网易云音乐")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(onClose != nil)
        .interactiveDismissDisabled(checking)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark", role: .close, action: onClose)
                        .disabled(checking)
                        .accessibilityIdentifier("account.login.close")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    loginTask = Task { await finishLogin() }
                } label: {
                    LoginCompletionLabel(checking: checking)
                }
                .disabled(checking || account.isAuthenticating || account.isLoggingOut)
                .accessibilityIdentifier("account.login.complete")
            }
        }
        .task(id: loadID) {
            pageError = nil
            do {
                for try await _ in browser.page.load(URLRequest(url: URL(string: "https://music.163.com/#")!)) { }
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                pageError = "无法打开网易云音乐官网：\(error.localizedDescription)"
            }
        }
        .onDisappear {
            let pendingLogin = loginTask
            pendingLogin?.cancel()
            browser.page.stopLoading()
            Task { await pendingLogin?.value }
        }
    }

    private func finishLogin() async {
        guard !Task.isCancelled else { return }
        checking = true
        error = nil
        errorTechnicalDetails = nil
        do {
            let cookies = await browser.dataStore.httpCookieStore.allCookies()
            try Task.checkCancellation()
            let credential = try NeteaseCredential(cookies: cookies)
            try await account.completeLogin(credential: credential)
            try Task.checkCancellation()
            checking = false
            completed()
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled else { return }
            checking = false
            self.error = error.localizedDescription
            errorTechnicalDetails = (error as? NeteaseAccountError)?.technicalDetails
        }
    }
}

struct LoginCompletionLabel: View {
    let checking: Bool

    var body: some View {
        HStack(spacing: 6) {
            if checking { ProgressView().controlSize(.small) }
            Text(checking ? "正在验证登录" : "完成")
        }
        .accessibilityElement(children: .combine)
    }
}

@Observable @MainActor
private final class NeteaseLoginBrowser {
    let dataStore = WKWebsiteDataStore.nonPersistent()
    let page: WebPage

    init() {
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = dataStore
        configuration.defaultNavigationPreferences.preferredContentMode = .desktop
        page = WebPage(configuration: configuration)
    }
}

#if DEBUG
#Preview("登录核查进度") {
    NavigationStack {
        Color(.systemBackground)
            .navigationTitle("登录网易云音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {} label: { LoginCompletionLabel(checking: true) }
                        .disabled(true)
                }
            }
    }
}
#endif
