import SwiftUI

struct PlaybackCacheSettingsPage: View {
    @Bindable var cache: OnlineAudioCacheStore
    @State private var confirmsClear = false

    var body: some View {
        Form {
            Section {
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
            } header: {
                Text("缓存策略")
            } footer: {
                Text(footerDescription)
            }

            Section("存储空间") {
                LabeledContent("已用空间", value: formattedUsage)
                    .accessibilityIdentifier("cache.usage")

                Button(role: .destructive) {
                    confirmsClear = true
                } label: {
                    HStack {
                        Text(cache.isClearing ? "正在清除缓存…" : "清除播放缓存")
                        Spacer()
                        if cache.isClearing { ProgressView() }
                    }
                }
                .disabled(cache.isClearing || cache.cachedBytes == 0)
                .accessibilityIdentifier("cache.clear")
            }
        }
        .navigationTitle("播放缓存")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("cache.page")
        .task {
            await cache.refreshUsage()
        }
        .alert("清除播放缓存？", isPresented: $confirmsClear) {
            Button("清除", role: .destructive) {
                Task { await cache.clearCache() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将移除已缓存的在线歌曲音频文件，不影响已下载的歌曲。")
        }
    }

    private var footerDescription: String {
        if !cache.limit.isEnabled {
            return "已关闭自动缓存。在线歌曲仍支持快速进度跳转，但不会在本地保留缓存副本。"
        }
        return "播放在线歌曲时自动在后台缓存音频，以加快反复拖动进度与再次播放的速度。超过上限后，会自动清除最久未播放的缓存。"
    }

    private var formattedUsage: String {
        ByteCountFormatter.string(fromByteCount: cache.cachedBytes, countStyle: .file)
    }
}
