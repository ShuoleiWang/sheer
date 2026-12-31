// swift-tools-version: 6.0
import PackageDescription

// FFmpeg comes from Homebrew; scripts/bundle.sh copies the dylibs into the .app.
let ff = "/opt/homebrew/opt/ffmpeg"

let package = Package(
    name: "Sheer",
    platforms: [.macOS("26.0")],
    targets: [
        .target(
            name: "SheerCore",
            path: "Sources/SheerCore",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I\(ff)/include", "-Wno-deprecated-declarations"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(ff)/lib"]),
                .linkedLibrary("avformat"), .linkedLibrary("avcodec"), .linkedLibrary("avutil"),
                .linkedLibrary("swscale"), .linkedLibrary("swresample"), .linkedLibrary("avfilter"),
                .linkedFramework("AVFoundation"), .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"), .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio"), .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"), .linkedFramework("ImageIO"),
            ]
        ),
        .executableTarget(
            name: "Sheer",
            dependencies: ["SheerCore"],
            path: "Sources/Sheer",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "sheercli",
            dependencies: ["SheerCore"],
            path: "Sources/sheercli",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
