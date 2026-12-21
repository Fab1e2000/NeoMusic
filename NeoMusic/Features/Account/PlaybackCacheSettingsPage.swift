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

                Picker(selection: $cache.limit) {
                    ForEach(OnlineAudioCacheLimit.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                } label: {
                    Text("自动清理上限")
                }
                .pickerStyle(.navigationLink)
                .accessibilityIdentifier("cache.limit")

                if cache.limit.isEnabled {
                    Toggle("允许蜂窝网络缓存", isOn: $cache.allowsCellular)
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
                    Text("已下载歌曲")
                } footer: {
                    Text("已下载的歌曲与歌词永久保存在本地，独立于在线播放缓存，不会随清理缓存而删除；如需管理请前往资料库「已下载」。")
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
        return "播放在线歌曲时自动在本地保留临时缓存，以加快拖动进度与再次播放；超出上限后会自动清理最久未播放的缓存。"
    }

    private var formattedCacheUsage: String {
        ByteCountFormatter.string(fromByteCount: cache.cachedBytes, countStyle: .file)
    }

    private func formattedDownloadUsage(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
