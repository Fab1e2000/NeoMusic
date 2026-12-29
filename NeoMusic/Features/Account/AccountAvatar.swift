import FrontAMNavigation
import SwiftUI

struct AccountAvatar: View {
    let account: NeteaseAccount
    let size: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var decodedImage: UIImage?
    @State private var decodedTaskKey: AvatarTaskKey?
    @State private var decodedUserID: Int64?

    private struct AvatarTaskKey: Equatable {
        let token: UUID?
        let pixels: Int
    }

    private var pixels: Int { max(1, Int(ceil(size * displayScale))) }

    private var taskKey: AvatarTaskKey {
        AvatarTaskKey(token: account.avatarData == nil ? nil : account.avatarToken, pixels: pixels)
    }

    private var displayedImage: UIImage? {
        guard let data = account.avatarData else { return nil }
        let token = account.avatarToken
        if let cached = AccountAvatarImages.cachedImage(token: token, pixels: pixels) { return cached }
        if account.startupAvatarData != nil, pixels <= NeteaseAvatarSnapshot.maximumPixelSize {
            return AccountAvatarImages.startupImage(data, token: token, pixels: pixels)
        }
        if decodedTaskKey == taskKey { return decodedImage }
        if let userID = account.profile?.userID, decodedUserID == userID { return decodedImage }
        return nil
    }

    var body: some View {
        Group {
            if let image = displayedImage {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Circle()
                    .fill(LinearGradient(colors: [Color(red: 0.67, green: 0.77, blue: 0.90),
                                                 Color(red: 0.47, green: 0.51, blue: 0.73)],
                                         startPoint: .top, endPoint: .bottom))
                    .overlay {
                        Text("NM")
                            .font(.system(size: size * 0.447, weight: .semibold))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
        .task(id: taskKey) {
            let key = taskKey
            let currentUserID = account.profile?.userID
            guard let token = key.token, let data = account.avatarData else {
                decodedImage = nil
                decodedTaskKey = key
                decodedUserID = nil
                return
            }
            if let cached = AccountAvatarImages.cachedImage(token: token, pixels: key.pixels) {
                decodedImage = cached
                decodedTaskKey = key
                decodedUserID = currentUserID
                return
            }
            if account.startupAvatarData != nil, key.pixels <= NeteaseAvatarSnapshot.maximumPixelSize,
               let startup = AccountAvatarImages.startupImage(data, token: token, pixels: key.pixels) {
                decodedImage = startup
                decodedTaskKey = key
                decodedUserID = currentUserID
                return
            }
            let image = await AccountAvatarImages.loadImage(data, token: token, pixels: key.pixels)
            guard !Task.isCancelled else { return }
            decodedImage = image
            decodedTaskKey = key
            decodedUserID = currentUserID
        }
    }
}

@MainActor private enum AccountAvatarImages {
    private static let cache: NSCache<Key, UIImage> = {
        let cache = NSCache<Key, UIImage>()
        cache.totalCostLimit = 2 * 1_024 * 1_024
        return cache
    }()
    private static var inFlight: [TaskKey: Task<UIImage?, Never>] = [:]

    private struct TaskKey: Hashable {
        let token: UUID
        let pixels: Int
    }

    static func cachedImage(token: UUID, pixels: Int) -> UIImage? {
        cache.object(forKey: Key(token: token, pixels: pixels))
    }

    static func startupImage(_ data: Data, token: UUID, pixels: Int) -> UIImage? {
        guard let decoded = decodeThumbnail(data, pixels: min(pixels, NeteaseAvatarSnapshot.maximumPixelSize)) else { return nil }
        let image = UIImage(cgImage: decoded.cgImage)
        cache.setObject(image, forKey: Key(token: token, pixels: pixels), cost: decoded.cost)
        return image
    }

    static func loadImage(_ data: Data, token: UUID, pixels: Int) async -> UIImage? {
        let key = Key(token: token, pixels: pixels)
        if let image = cache.object(forKey: key) { return image }
        let taskKey = TaskKey(token: token, pixels: pixels)
        if let existing = inFlight[taskKey] { return await existing.value }
        let task = Task<UIImage?, Never> {
            let decoded = await Task.detached(priority: .utility) {
                decodeThumbnail(data, pixels: pixels)
            }.value
            guard let decoded else { return nil }
            let image = UIImage(cgImage: decoded.cgImage)
            cache.setObject(image, forKey: key, cost: decoded.cost)
            return image
        }
        inFlight[taskKey] = task
        let image = await task.value
        inFlight[taskKey] = nil
        return image
    }

    private nonisolated static func decodeThumbnail(_ data: Data, pixels: Int) -> (cgImage: CGImage, cost: Int)? {
        guard let thumbnail = ImageSourceThumbnail.image(data, maxPixels: pixels) else { return nil }
        return (thumbnail, thumbnail.bytesPerRow * thumbnail.height)
    }

    private final class Key: NSObject {
        let token: UUID
        let pixels: Int
        init(token: UUID, pixels: Int) { self.token = token; self.pixels = pixels }
        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(token)
            hasher.combine(pixels)
            return hasher.finalize()
        }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Key else { return false }
            return pixels == other.pixels && token == other.token
        }
    }
}

struct OpenAccountPageAction {
    var handler: (() -> Void)?

    func callAsFunction() -> Bool {
        guard let handler else { return false }
        handler()
        return true
    }
}

extension EnvironmentValues {
    @Entry var openAccountPage = OpenAccountPageAction()
}

struct AccountButton: View {
    @Environment(NeteaseAccount.self) private var account
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openAccountPage) private var openAccountPage
    @State private var isPresented = false

    var body: some View {
        Button {
            if !openAccountPage() {
                isPresented = true
            }
        } label: {
            AccountAvatar(account: account, size: 36)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("账户")
        .accessibilityIdentifier("account.open")
        .sheet(isPresented: $isPresented) {
            AccountPage(account: account)
                .preferredColorScheme(colorScheme)
                .presentationSizing(.page)
        }
    }
}

struct SidebarAccountFooter: View {
    @Environment(NeteaseAccount.self) private var account
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openAccountPage) private var openAccountPage
    @State private var isPresented = false

    var body: some View {
        Button {
            if !openAccountPage() {
                isPresented = true
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(account: account, size: 32)
                Text(account.profile?.nickname ?? "登录云音乐")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 22)
            .padding(.trailing, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(.bar, ignoresSafeAreaEdges: .bottom)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color(uiColor: .separator).opacity(0.35))
                    .frame(height: 0.5)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("账户")
        .accessibilityIdentifier("sidebar.account.open")
        .sheet(isPresented: $isPresented) {
            AccountPage(account: account)
                .preferredColorScheme(colorScheme)
                .presentationSizing(.page)
        }
    }
}

struct AccountToolbar: ToolbarContent {
    @Environment(\.frontAMSidebarVisible) private var sidebarVisible

    var body: some ToolbarContent {
        if !sidebarVisible {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) { AccountButton() }
        }
    }
}
