import SwiftUI
import WidgetKit

struct NowPlayingWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: NowPlayingWidgetSnapshot
}

struct NowPlayingWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingWidgetEntry {
        NowPlayingWidgetEntry(date: Date(), snapshot: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingWidgetEntry) -> Void) {
        let stored = NowPlayingWidgetStore.readSnapshot()
        if context.isPreview, stored.current == nil {
            completion(placeholder(in: context))
            return
        }
        completion(NowPlayingWidgetEntry(date: Date(), snapshot: stored))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingWidgetEntry>) -> Void) {
        let entry = NowPlayingWidgetEntry(date: Date(), snapshot: NowPlayingWidgetStore.readSnapshot())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NowPlayingWidgetConstants.widgetKind, provider: NowPlayingWidgetProvider()) { entry in
            NowPlayingWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("正在播放")
        .description("在主屏幕以纯净专辑封面展示当前正在播放的歌曲，轻点打开 NeoMusic。")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}
