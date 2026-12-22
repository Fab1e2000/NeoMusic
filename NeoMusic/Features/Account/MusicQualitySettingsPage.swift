import SwiftUI

struct MusicQualitySettingsPage: View {
    @Bindable var music: NeteaseMusicStore
    var downloads: NeteaseDownloadStore? = nil
    @Environment(\.songRowPlayback) private var playback

    var body: some View {
        Form {
            Section("流播放音质") {
                qualityPicker("Wi-Fi 播放", selection: $music.wifiQuality)
                    .accessibilityIdentifier("quality.wifi")
                qualityPicker("蜂窝网络播放", selection: $music.cellularQuality)
                    .accessibilityIdentifier("quality.cellular")
            }
            if let model = playback as? NowPlayingModel {
                @Bindable var model = model
                Section {
                    Toggle("AutoMix 智能衔接", isOn: $model.isAutoMixEnabled)
                        .accessibilityIdentifier("playback.autoMix")
                    if model.isAutoMixEnabled {
                        Picker("对拍门槛", selection: $model.autoMixThreshold) {
                            Text("标准（0.42）").tag(AutoMixThreshold.standard)
                            Text("宽松（0.20）").tag(AutoMixThreshold.relaxed)
                        }
                        .accessibilityIdentifier("playback.autoMixThreshold")
                    }
                } footer: {
                    Text(model.autoMixStatus ?? "适用于本地、已下载和在线歌曲。在线歌曲需要提前补取音频，可能使用蜂窝流量。宽松档会尝试更多组合，节拍不清晰时可能出现错拍。")
                }
            }
            if let downloads { DownloadQualitySection(downloads: downloads) }
            Section {
                LabeledContent("当前音质", value: actualQuality)
                    .accessibilityIdentifier("quality.actual")
            }
        }
        .navigationTitle("音质与音效")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("quality.page")
    }

    private var actualQuality: String {
        Self.actualQuality(for: playback as? NowPlayingModel)
    }

    static func actualQuality(for model: NowPlayingModel?) -> String {
        guard let model, model.hasCurrent else { return "未在播放在线歌曲" }
        if model.displaysDownloadedQuality() {
            if let value = model.actualQuality {
                let title = NeteaseMusicQuality(rawValue: value)?.title ?? value
                return "已下载（\(title)）"
            }
            if let format = model.loadedAudioFileFormat {
                return "已下载（\(format)）"
            }
            return "已下载"
        }
        guard model.current.isOnline, let value = model.actualQuality else { return "未在播放在线歌曲" }
        return NeteaseMusicQuality(rawValue: value)?.title ?? value
    }

    private func qualityPicker(_ title: String, selection: Binding<NeteaseMusicQuality>) -> some View {
        Picker(selection: selection) {
            ForEach(NeteaseMusicQuality.allCases, id: \.self) { quality in
                Text(quality.title).tag(quality)
            }
        } label: { Text(title) }
        .pickerStyle(.navigationLink)
    }
}

struct MusicQualityFeedback: ViewModifier {
    var isVisible = true
    @Environment(\.libraryToastCenter) private var toasts

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if isVisible, let toasts, let presentation = toasts.current, case .error = presentation.toast {
                LibraryToastView(toast: presentation.toast, dismiss: { toasts.dismiss(presentation) }, openRoute: { _ in })
                    .padding(presentation.toast.insets)
            }
        }
    }
}

private struct DownloadQualitySection: View {
    @Bindable var downloads: NeteaseDownloadStore
    var body: some View {
        Section("下载") {
            Picker(selection: $downloads.quality) {
                ForEach(NeteaseMusicQuality.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: { Text("下载音质") }
            .pickerStyle(.navigationLink)
            .accessibilityIdentifier("quality.download")
            Toggle("允许蜂窝网络下载", isOn: $downloads.allowsCellular)
                .accessibilityIdentifier("quality.download.cellular")
        }
    }
}
