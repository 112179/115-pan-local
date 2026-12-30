// swift-tools-version: 6.0

// 供 xtool 交叉编译使用（Linux 上直接产出未签名 .ipa，无需 Xcode）：
//   xtool dev build -c release --ipa
// 产物：xtool/Pan115Local.ipa

import PackageDescription

let package = Package(
    name: "Pan115Local",
    platforms: [
        .iOS(.v18),
    ],
    products: [
        .library(
            name: "Pan115Local",
            targets: ["Pan115Local"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/attaswift/BigInt.git", from: "5.3.0"),
        .package(url: "https://github.com/mpvkit/MPVKit", exact: "1.1.0-n9.0.2"),
    ],
    targets: [
        .target(
            name: "Pan115Local",
            dependencies: [
                .product(name: "BigInt", package: "BigInt"),
                .product(name: "MPVKit", package: "MPVKit"),
            ],
            path: "Sources",
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedLibrary("xml2"),
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("iconv"),
                .linkedLibrary("expat"),
                .linkedLibrary("resolv"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreText"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("CFNetwork"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("OpenGLES"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("Metal"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreTelephony"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Photos"),
                .linkedFramework("CoreLocation"),
                .linkedFramework("WebKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
