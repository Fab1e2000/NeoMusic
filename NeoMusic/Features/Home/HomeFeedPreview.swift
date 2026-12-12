#if DEBUG
import SwiftUI

struct HomeFeedPreview: View {
    private let feedbackOverride: String?
    @State private var selected: String?
    @State private var heroScrollID: String?
    @State private var artworkSources = LibraryArtworkSources()
    @ScaledMetric(relativeTo: .title3) private var headingSize: CGFloat = 20

    private let titles = [
        "推荐歌单",
        "你的雷达歌单",
        "你关注的艺人新动向",
        "每周新热趋势",
        "场景歌单",
        "新碟上架",
        "排行榜"
    ]

    private let cards = [
        ["夜晚散步", "在路上的那些天", "今天的好心情"],
        ["私人雷达", "宝藏雷达", "时光雷达"],
        ["NEW ROMANCER", "塌陷于 38°C 的蓝", "我的流动"],
        ["独立电子新潮", "深夜合成器", "日系新声"],
        ["悠闲时光", "游戏时间", "夜色温柔"],
        ["明透", "余白の季節", "夜行列車"],
        ["热歌榜", "日语榜", "流行榜"]
    ]

    init(feedbackMode: String? = nil) {
        feedbackOverride = feedbackMode
        let requestedAction = DebugLaunchRouter.argument("-homeQuickActionPreviewAction").flatMap(HomeQuickAction.init(rawValue:))
        let waiting = (feedbackMode ?? DebugLaunchRouter.argument("-homeFeedbackPreview")) == "waiting"
        let initialAction = requestedAction ?? (waiting ? .heartMode : nil)
        _heroScrollID = State(initialValue: initialAction.map { "quick:\($0.rawValue)" })
    }

    private var previewStart: Int? {
        guard let section = DebugLaunchRouter.argument("-homeFeedPreviewSection") else { return nil }
        return Int(section.replacingOccurrences(of: "section-", with: ""))
    }

    private var feedbackMode: String? { feedbackOverride ?? DebugLaunchRouter.argument("-homeFeedbackPreview") }

    var body: some View {
        NavigationStack {
            Group {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: HomeMetrics.sectionSpacing) {
                        if previewStart == nil {
                            heroShelf.id("top")
                        }
                        if feedbackMode == "errors" {
                            HomeFeedIssueRow(issue: .init(id: "feed", title: "推荐内容", message: "部分推荐内容暂时未能更新。", sectionID: nil)) {
                                selected = "重新载入推荐内容"
                            }
                            .padding(.horizontal, HomeMetrics.margin)
                        }
                        if previewStart == nil {
                            shelf(titles[0], issue: previewIssue(0)) {
                                ForEach(cards[0].indices, id: \.self) { item in
                                    square(cards[0][item], subtitle: "", image: item)
                                }
                            }.id("section-0")
                            songs("根据你喜欢的歌曲推荐", seed: 0)
                            shelf(titles[1]) {
                                ForEach(cards[1].indices, id: \.self) { item in
                                    square(cards[1][item], subtitle: "", image: 3 + item)
                                }
                            }.id("section-1")
                            songs("专属你的「放松」精选", seed: 3)
                        }
                        ForEach(titles.indices.filter { $0 >= max(previewStart ?? 2, previewStart == nil ? 2 : 0) }, id: \.self) { index in
                            shelf(titles[index], showsContent: feedbackMode != "errors" || index != 2, issue: previewIssue(index)) {
                                ForEach(cards[index].indices, id: \.self) { item in
                                    let subtitle: String = {
                                        if index == 2 { return ["RIM", "46", "晴空乐队"][item] }
                                        if index == 5 { return ["明透", "春猿火", "ヰ世界情緒"][item] }
                                        return ""
                                    }()
                                    square(cards[index][item], subtitle: subtitle, image: index * 3 + item)
                                }
                            }.id("section-\(index)")
                            if previewStart == nil && index == 4 {
                                songs("新歌速递", seed: 2)
                            }
                        }
                    }
                    .padding(.top, 15)
                    .padding(.bottom, 32)
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle("主页")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar { AccountToolbar() }
            .safeAreaInset(edge: .bottom) {
                Text("效果预览 · 顶卡混排与原生动态流")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
            }
            .alert("预览内容", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                Button("好", role: .cancel) { selected = nil }
            } message: { Text(selected ?? "") }
        }
    }

    private func sampleArtwork(_ index: Int) -> Artwork {
        .image(Image(String(format: "AlbumSample%02d", index % 20 + 1)))
    }

    private func image(_ index: Int) -> some View {
        Image(String(format: "AlbumSample%02d", index % 20 + 1)).resizable().scaledToFill()
    }

    private var heroShelf: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: HomeMetrics.cardSpacing) {
                ForEach(heroDeckItems) { entry in
                    switch entry {
                    case .quickAction(let item):
                        HomeQuickActionCard(item: item, state: previewState(for: item.action)) {
                            selected = item.action.title
                        }
                        .id(entry.id)
                    case .coverCard(let card):
                        HomeFeaturedCoverHeroCard(
                            card: card,
                            similarState: previewState(for: .similarSongs),
                            ownerID: "preview",
                            sources: artworkSources,
                            sourceID: "preview:hero:\(card.id)",
                            prepareNavigation: { _ in },
                            playSimilarSeed: { _, seedTitle in
                                selected = "从「\(seedTitle)」播放相似歌曲推荐"
                            }
                        )
                        .id(entry.id)
                    case .similarArtists(let card):
                        HomeSimilarArtistsHeroCard(card: card, state: .idle) {
                            selected = "播放「\(card.title)」"
                        }
                        .id(entry.id)
                    case .similarSongs(let card):
                        HomeSimilarSongsHeroCard(card: card, state: .idle) {
                            selected = "播放「\(card.title)」"
                        }
                        .id(entry.id)
                    case .radarPlaylist(let card):
                        HomeRadarPlaylistHeroCard(
                            card: card,
                            ownerID: "preview",
                            sources: artworkSources,
                            sourceID: "preview:hero:\(card.id)",
                            prepareNavigation: { _ in }
                        )
                        .id(entry.id)
                    case .placeholder(let card):
                        HomeHeroPlaceholderHeroCard(card: card)
                            .id(entry.id)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, HomeMetrics.margin, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .scrollPosition(id: $heroScrollID, anchor: .leading)
    }

    private var heroDeckItems: [HomeHeroDeckItem] {
        let map = Dictionary(uniqueKeysWithValues: quickActions.map { ($0.action, $0) })
        var result: [HomeHeroDeckItem] = []
        if let daily = map[.dailySongs] { result.append(.quickAction(daily)) }
        result.append(.coverCard(.init(
            id: "album:1",
            eyebrow: "最新发行",
            title: "NEW ROMANCER",
            subtitle: "RIM",
            artwork: sampleArtwork(1),
            action: .navigate(.album("catalog:album:1"))
        )))
        if let heart = map[.heartMode] { result.append(.quickAction(heart)) }
        result.append(.coverCard(.init(
            id: "similar:2",
            eyebrow: "从「スロウリー」听起",
            title: "相似歌曲推荐",
            subtitle: "明透 与相似曲风",
            artwork: sampleArtwork(5),
            action: .playSimilar(seedSongID: 2, seedTitle: "スロウリー")
        )))
        if let roaming = map[.privateRoaming] { result.append(.quickAction(roaming)) }
        result.append(.radarPlaylist(.init(
            id: "playlist:3136952023",
            playlistID: 3136952023,
            theme: .privateRadar,
            title: "私人雷达",
            artistNames: ["ELECTROCUTICA", "Haruno", "ASU", "Maigo Hanyuu", "Michael Azusa", "Milkoi", "wotaku", "syudou"],
            route: .playlist("home:playlist:3136952023")
        )))
        if let hot = map[.hotSongs] { result.append(.quickAction(hot)) }
        return result
    }

    private var quickActions: [HomeQuickActionItem] {
        let covers: [HomeQuickAction: String] = [.dailySongs: "daily", .heartMode: "radar", .hotSongs: "hot"]
        let subtitles: [HomeQuickAction: String] = [
            .dailySongs: "P*Light、巡音ルカ、ilem、不凋花project、MOCKER44.、星尘",
            .hotSongs: "周杰伦、林俊杰、陈奕迅、邓紫棋、陶喆、方大同"
        ]
        return HomeMusicIntegration.featuredCards.map { card in
            .init(action: card.action, artwork: covers[card.action].flatMap(quickArtwork), subtitle: subtitles[card.action] ?? card.subtitle)
        }
    }

    private func quickArtwork(_ name: String) -> Artwork? {
        if DebugLaunchRouter.argument("-homeQuickActionPreviewState") == "missing" { return nil }
        guard let directory = DebugLaunchRouter.argument("-homeQuickActionArtworkDirectory") else { return nil }
        return .file(URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("\(name).jpg"))
    }

    private func previewState(for action: HomeQuickAction) -> HomeQuickActionState {
        if feedbackMode == "waiting", [.dailySongs, .heartMode].contains(action) { return .loading }
        let target = DebugLaunchRouter.argument("-homeQuickActionPreviewAction").flatMap(HomeQuickAction.init(rawValue:)) ?? .dailySongs
        guard action == target else { return .idle }
        if feedbackMode == "waiting" { return .loading }
        switch DebugLaunchRouter.argument("-homeQuickActionPreviewState") {
        case "loading": return .loading
        case "failed": return .failed("连接暂时中断，请重试。")
        case "missing": return .failed("请先播放一首音乐。")
        default: return .idle
        }
    }

    private func previewIssue(_ index: Int) -> HomeFeedIssue? {
        guard feedbackMode == "errors", [0, 2].contains(index) else { return nil }
        return .init(
            id: "section-\(index)",
            title: titles[index],
            message: index == 0 ? "暂时未能更新，仍显示上次的推荐歌单。" : "艺人新动向载入失败，请重试。",
            sectionID: "section-\(index)"
        )
    }

    private func shelf<Content: View>(_ title: String, snapping: Bool = false, showsContent: Bool = true,
                                      issue: HomeFeedIssue? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: HomeMetrics.headingSpacing) {
            Text(title)
                .font(.system(size: headingSize, weight: .bold))
                .padding(.horizontal, HomeMetrics.margin)
                .accessibilityAddTraits(.isHeader)
            let shelf = ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: HomeMetrics.cardSpacing, content: content).scrollTargetLayout()
            }
            .contentMargins(.horizontal, HomeMetrics.margin, for: .scrollContent)
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            if showsContent {
                if snapping { shelf.scrollTargetBehavior(.viewAligned) }
                else { shelf }
            }
            if let issue {
                HomeFeedIssueRow(issue: issue) { selected = "重新载入\(issue.title)" }
                    .padding(.horizontal, HomeMetrics.margin)
            }
        }
    }

    private func square(_ title: String, subtitle: String, image index: Int) -> some View {
        Button { selected = title } label: {
            VStack(alignment: .leading, spacing: 5) {
                image(index)
                    .frame(width: HomeMetrics.artworkSize, height: HomeMetrics.artworkSize)
                    .clipped()
                    .clipShape(.rect(cornerRadius: 8))
                Text(title).font(.subheadline).lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: HomeMetrics.artworkSize, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func songs(_ title: String, seed: Int) -> some View {
        shelf(title, snapping: true) {
            ForEach(0..<3) { group in
                VStack(spacing: 0) {
                    ForEach(0..<3) { row in
                        let index = (seed + group * 3 + row) % 6
                        let name = ["before light", "束花线", "溶けきれない背景", "雨女", "コンパスローズ", "いつか分かる"][index]
                        Button { selected = name } label: {
                            HStack(spacing: 12) {
                                image(index + 10)
                                    .frame(width: 48, height: 48)
                                    .clipped()
                                    .clipShape(.rect(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name).font(.subheadline).lineLimit(1)
                                    Text(["keeno", "花譜", "kiyuu", "TsukiP", "世界電情", "nananinari"][index])
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(height: 64)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        if row < 2 { Divider().padding(.leading, 60) }
                    }
                }
                .containerRelativeFrame(.horizontal, count: 1, spacing: 32)
                .padding(.trailing, 12)
            }
        }
    }
}
#endif
