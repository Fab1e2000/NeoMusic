// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AudioTags",
    platforms: [.iOS(.v17)],
    products: [.library(name: "AudioTagBridge", targets: ["AudioTagBridge"])],
    dependencies: [
        .package(url: "https://github.com/sbooth/CXXTagLib.git", exact: "2.3.2")
    ],
    targets: [
        .target(name: "AudioTagBridge", dependencies: [.product(name: "taglib", package: "CXXTagLib")], publicHeadersPath: "include",
                cxxSettings: [.unsafeFlags(["-fobjc-arc"])],
                linkerSettings: [.linkedFramework("Foundation")])
    ],
    cxxLanguageStandard: .cxx17
)
