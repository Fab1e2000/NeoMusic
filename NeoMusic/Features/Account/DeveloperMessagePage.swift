import SwiftUI

struct DeveloperMessagePage: View {
    @State private var message: DeveloperMessage?
    @State private var renderedMessageBody: AttributedString
    @State private var isLoading = false
    @State private var errorMessage: String?

    @State private var loadToken = UUID()

    init() {
        let cached = AppReleaseService.cachedDeveloperMessage()
        _message = State(initialValue: cached)
        _renderedMessageBody = State(initialValue: cached.map { Self.renderedBody($0.body) } ?? AttributedString())
    }

    var body: some View {
        List {
            if let message {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        if !message.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(message.title)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.primary)
                        }

                        if let metadata = metadataText(for: message) {
                            Text(metadata)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        Divider()

                        Text(renderedMessageBody)
                            .font(.body)
                            .lineSpacing(6)
                            .foregroundStyle(.primary)
                    }
                    .padding(.vertical, 6)
                } footer: {
                    if let errorMessage {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("当前显示上次缓存的内容（\(errorMessage)）")
                            Button("重新加载") {
                                Task { await load() }
                            }
                            .font(.footnote.weight(.medium))
                            .disabled(isLoading)
                        }
                        .padding(.top, 4)
                    } else if isLoading {
                        Text("正在同步最新留言…")
                    }
                }
            } else if isLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在获取开发者留言…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 28)
                }
            } else if let errorMessage {
                Section {
                    ContentUnavailableView {
                        Label("无法载入留言", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("重试") {
                            Task { await load() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("开发者留言板")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await load()
        }
        .task {
            if message == nil, let cached = AppReleaseService.cachedDeveloperMessage() {
                message = cached
                renderedMessageBody = Self.renderedBody(cached.body)
            }
            await load()
        }
        .accessibilityIdentifier("account.developerMessage.page")
    }

    private func load() async {
        guard !isLoading, !Task.isCancelled else { return }
        let token = UUID()
        loadToken = token
        isLoading = true
        defer { if loadToken == token { isLoading = false } }
        errorMessage = nil

        do {
            let fetched = try await AppReleaseService.fetchDeveloperMessage()
            guard !Task.isCancelled, loadToken == token else { return }
            message = fetched
            renderedMessageBody = Self.renderedBody(fetched.body)
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, loadToken == token else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func metadataText(for message: DeveloperMessage) -> String? {
        var parts: [String] = []
        if let author = message.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            parts.append(author)
        }
        if let date = message.formattedUpdatedDate, !date.isEmpty {
            parts.append("更新于 \(date)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func renderedBody(_ raw: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        return (try? AttributedString(markdown: raw, options: options)) ?? AttributedString(raw)
    }
}
