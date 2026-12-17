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
        .package(url: "https://github.com/superuser404notfound/AetherEngine", from: "7.68.0"),
    ],
    targets: [
        .target(
            name: "Pan115Local",
            dependencies: [
                .product(name: "BigInt", package: "BigInt"),
                .product(name: "AetherEngine", package: "AetherEngine"),
            ],
            path: "Sources"
        ),
    ]
)
