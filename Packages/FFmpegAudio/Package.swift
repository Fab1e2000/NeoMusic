// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FFmpegAudio",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "FFmpegAudio",
            targets: ["FFmpegAudio"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/codewithtamim/ffmpeg-kit-spm.git", exact: "1.0.1"),
    ],
    targets: [
        .target(
            name: "CFFmpegAudio",
            dependencies: [
                .product(name: "libavformat", package: "ffmpeg-kit-spm"),
                .product(name: "libavcodec", package: "ffmpeg-kit-spm"),
                .product(name: "libswresample", package: "ffmpeg-kit-spm"),
                .product(name: "libavutil", package: "ffmpeg-kit-spm"),
            ],
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("VideoToolbox"),
            ]
        ),
        .target(
            name: "FFmpegAudio",
            dependencies: ["CFFmpegAudio"]
        ),
        .testTarget(
            name: "FFmpegAudioTests",
            dependencies: ["FFmpegAudio"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
