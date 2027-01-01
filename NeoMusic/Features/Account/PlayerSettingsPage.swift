import SwiftUI

struct PlayerSettingsPage: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.songRowPlayback) private var playback
    @Environment(PlayerLyricsController.self) private var lyricsController: PlayerLyricsController?
    @AppStorage(AppDefaultsKey.lyricsControlsAutoHideEnabled) private var lyricsAutoHideEnabled = LyricsControlsAutoHideSettings.defaultEnabled
    @AppStorage(AppDefaultsKey.lyricsControlsAutoHideDuration) private var lyricsAutoHideDuration = LyricsControlsAutoHideSettings.defaultDuration
    @AppStorage(AppDefaultsKey.amllLyricsEnabled) private var amllLyricsEnabled = false

    private var clampedAutoHideDuration: Double {
        LyricsControlsAutoHideSettings.clampedDuration(lyricsAutoHideDuration)
    }

    private var autoHideDurationBinding: Binding<Double> {
        Binding(
            get: { clampedAutoHideDuration },
            set: { lyricsAutoHideDuration = LyricsControlsAutoHideSettings.clampedDuration($0) }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("自动收起播放控件", isOn: $lyricsAutoHideEnabled)
                    .accessibilityIdentifier("player.lyricsAutoHide.enabled")
                if lyricsAutoHideEnabled {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("收起时长")
                            Spacer()
                            Text("\(Int(clampedAutoHideDuration)) 秒")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: autoHideDurationBinding,
                            in: LyricsControlsAutoHideSettings.durationRange,
                            step: 1
                        ) {
                            Text("收起时长")
                        } minimumValueLabel: {
                            Text("2 秒").font(.caption).foregroundStyle(.secondary)
                        } maximumValueLabel: {
                            Text("15 秒").font(.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("player.lyricsAutoHide.duration")
                    }
                }
            } header: {
                Text("歌词页")
            } footer: {
                Text(autoHideFooter)
            }

            Section {
                Toggle("AMLL 逐词歌词库", isOn: $amllLyricsEnabled)
                    .accessibilityIdentifier("account.amllLyrics")
            } header: {
                Text("逐词歌词")
            } footer: {
                Text("开启后优先使用网易云官方逐词歌词；未提供时自动从开源 AMLL 词库匹配逐词歌词，未命中则回退普通歌词。")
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
                                Text("标准").tag(AutoMixThreshold.standard)
                                Text("宽松").tag(AutoMixThreshold.relaxed)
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
                } header: {
                    Text("歌曲过渡")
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
        }
        .navigationTitle("播放器")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("player.settings.page")
        .onChange(of: amllLyricsEnabled) { _, _ in
            Task { await lyricsController?.invalidateRemoteLyrics() }
        }
    }

    private var autoHideFooter: String {
        if horizontalSizeClass == .regular {
            if lyricsAutoHideEnabled {
                return "在单栏全屏歌词页播放且无操作后自动隐藏底部播放控件，大幅滑动翻看歌词时仍会临时收起；宽屏分栏布局下控件始终显示。"
            }
            return "关闭后不再因无操作自动隐藏播放控件，大幅滑动翻看歌词时仍会临时收起；宽屏分栏布局下控件始终显示。"
        }
        if lyricsAutoHideEnabled {
            return "在歌词页播放且无操作后自动隐藏底部播放控件，大幅滑动翻看歌词时仍会临时收起。"
        }
        return "关闭后不再因无操作自动隐藏播放控件，大幅滑动翻看歌词时仍会临时收起。"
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
}
