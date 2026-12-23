import SwiftUI

struct PlaybackCacheSettingsPage: View {
    @Bindable var cache: OnlineAudioCacheStore
    var downloads: NeteaseDownloadStore? = nil
    @State private var confirmsClear = false

    var body: some View {
        Form {
            Section {
                LabeledContent("已用缓存", value: formattedCacheUsage)
                    .accessibilityIdentifier("cache.usage")

                NavigationLink {
                    CacheLimitSelectionPage(cache: cache)
                } label: {
                    LabeledContent("缓存上限", value: cache.limit.title)
                }
                .accessibilityIdentifier("cache.limit")

                if cache.limit.isEnabled {
                    Toggle("蜂窝网络提前预缓存", isOn: $cache.allowsCellular)
                        .accessibilityIdentifier("cache.cellular")
                }

                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    HStack {
                        Text(cache.isClearing ? "正在清除缓存…" : "清除在线播放缓存")
                        Spacer()
                        if cache.isClearing { ProgressView() }
                    }
                }
                .disabled(cache.isClearing || cache.cachedBytes == 0)
                .accessibilityIdentifier("cache.clear")
            } header: {
                Text("在线播放缓存")
            } footer: {
                Text(cacheFooterDescription)
            }

            if let downloads {
                Section {
                    LabeledContent("已用空间", value: formattedDownloadUsage(downloads.downloadedStorage.totalBytes))
                        .accessibilityIdentifier("storage.downloads.usage")

                    LabeledContent("已下载曲目", value: "\(downloads.downloadedStorage.songCount) 首")
                        .accessibilityIdentifier("storage.downloads.count")
                } header: {
                    Text("云音乐已下载")
                } footer: {
                    Text("仅统计通过网易云音乐下载的歌曲与歌词，不包含手动放入「音乐」文件夹的本地音频；已下载内容独立于在线播放缓存，不会随清理缓存而删除，如需管理请前往资料库「已下载」。")
                }
            }
        }
        .navigationTitle("存储与缓存")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("cache.page")
        .task {
            async let refreshCache: Void = cache.refreshUsage()
            async let refreshDownloads: Void = downloads?.refreshDownloadedStorage() ?? ()
            _ = await (refreshCache, refreshDownloads)
        }
        .alert("清除在线播放缓存？", isPresented: $confirmsClear) {
            Button("清除", role: .destructive) {
                Task { await cache.clearCache() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅移除在线试听产生的临时缓存文件，不会影响已下载的歌曲。")
        }
    }

    private var cacheFooterDescription: String {
        if !cache.limit.isEnabled {
            return "已关闭自动缓存。播放在线歌曲时不会在本地保留临时缓存副本，不影响已下载的歌曲。"
        }
        return "播放在线歌曲时自动在本地保留临时缓存，以加快拖动进度与再次播放，超出上限后会自动清理最久未播放的缓存。关闭「蜂窝网络提前预缓存」时，移动网络下不会提前预缓存整首歌曲，但完整听完的歌曲仍会在不消耗额外流量的前提下保留本地缓存。"
    }

    private var formattedCacheUsage: String {
        ByteCountFormatter.string(fromByteCount: cache.cachedBytes, countStyle: .file)
    }

    private func formattedDownloadUsage(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct CacheLimitSelectionPage: View {
    @Bindable var cache: OnlineAudioCacheStore
    @Environment(\.dismiss) private var dismiss
    @State private var checkingUsage = false
    @State private var confirmsDisableCache = false

    var body: some View {
        Form {
            ForEach(OnlineAudioCacheLimit.allCases, id: \.self) { option in
                Button {
                    select(option)
                } label: {
                    HStack {
                        Text(option.title)
                            .foregroundStyle(.primary)
                        Spacer()
                        if cache.limit == option {
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                                .foregroundStyle(.tint)
                        }
                    }
                    .contentShape(.rect)
                }
                .accessibilityAddTraits(cache.limit == option ? .isSelected : [])
            }
        }
        .disabled(checkingUsage)
        .task(id: checkingUsage) {
            guard checkingUsage else { return }
            defer { if checkingUsage { checkingUsage = false } }
            let needsConfirmation = await cache.needsDisableConfirmation()
            guard !Task.isCancelled else { return }
            checkingUsage = false
            if needsConfirmation {
                confirmsDisableCache = true
            } else {
                cache.limit = .disabled
                dismiss()
            }
        }
        .navigationTitle("缓存上限")
        .navigationBarTitleDisplayMode(.inline)
        .alert("关闭缓存并清除现有缓存？", isPresented: $confirmsDisableCache) {
            Button("关闭并清除", role: .destructive) {
                cache.limit = .disabled
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("关闭自动缓存后，将同时清除当前已保存的在线播放临时缓存，不会影响已下载的歌曲。")
        }
    }

    private func select(_ option: OnlineAudioCacheLimit) {
        if option == .disabled, cache.limit.isEnabled {
            checkingUsage = true
        } else {
            cache.limit = option
            dismiss()
        }
    }
}
