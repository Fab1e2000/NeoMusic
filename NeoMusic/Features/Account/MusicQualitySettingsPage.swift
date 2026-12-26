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
                Section {
                    Picker("推荐方式", selection: $model.autoplayMode) {
                        ForEach(AutoplayMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .accessibilityIdentifier("playback.autoplayMode")
                } header: {
                    Text("自动连播")
                } footer: {
                    Text(model.autoplayMode.explanation)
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
            return "开启后可在 AutoMix 与交叉淡化之间切换。"
        }
        switch model.songTransitionStyle {
        case .autoMix:
            return model.autoMixStatus ?? "根据节拍自动衔接下一首歌曲。"
        case .crossfade:
            return "在曲目结尾平滑淡出并淡入下一首，同专辑连播保持原样。"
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
