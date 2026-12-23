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
                    Toggle("歌曲过渡", isOn: $model.isSongTransitionEnabled)
                        .accessibilityIdentifier("playback.songTransition")
                    if model.isSongTransitionEnabled {
                        Picker("过渡方式", selection: $model.songTransitionStyle) {
                            Text("AutoMix 智能衔接").tag(SongTransitionStyle.autoMix)
                            Text("交叉淡化").tag(SongTransitionStyle.crossfade)
                        }
                        .accessibilityIdentifier("playback.songTransitionStyle")
                        if model.songTransitionStyle == .autoMix {
                            Picker("对拍门槛", selection: $model.autoMixThreshold) {
                                Text("标准（0.42）").tag(AutoMixThreshold.standard)
                                Text("宽松（0.20）").tag(AutoMixThreshold.relaxed)
                            }
                            .accessibilityIdentifier("playback.autoMixThreshold")
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("淡化时长")
                                    Spacer()
                                    Text("\(Int(model.crossfadeDuration.rounded())) 秒")
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                Slider(
                                    value: $model.crossfadeDuration,
                                    in: LocalPlaybackEngine.crossfadeDurationRange,
                                    step: 1
                                ) {
                                    Text("淡化时长")
                                } minimumValueLabel: {
                                    Text("1 秒").font(.caption).foregroundStyle(.secondary)
                                } maximumValueLabel: {
                                    Text("12 秒").font(.caption).foregroundStyle(.secondary)
                                }
                                .accessibilityIdentifier("playback.crossfadeDuration")
                            }
                        }
                    }
                } footer: {
                    Text(Self.transitionFooter(for: model))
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

    static func transitionFooter(for model: NowPlayingModel) -> String {
        guard model.isSongTransitionEnabled else {
            return "开启后可在「AutoMix 智能衔接」与「交叉淡化」之间二选一；播放器中的过渡按钮将直接开关当前所选方式。"
        }
        switch model.songTransitionStyle {
        case .autoMix:
            return model.autoMixStatus ?? "根据节拍自动对拍衔接，适用于本地、已下载和在线歌曲。在线歌曲需要提前补取音频，可能使用蜂窝流量。宽松档会尝试更多组合，节拍不清晰时可能出现错拍。播放器中的过渡按钮当前控制 AutoMix。"
        case .crossfade:
            let seconds = Int(model.crossfadeDuration.rounded())
            return "在歌曲结尾最后 \(seconds) 秒平滑淡出并淡入下一首，不变速、不跳过前奏，同专辑连播自动保持原样无缝。播放器中的过渡按钮当前控制交叉淡化。"
        }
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
