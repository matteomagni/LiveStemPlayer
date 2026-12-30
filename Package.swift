// swift-tools-version:5.3

import PackageDescription

let package = Package(
    name: "LiveStemPlayer",
    platforms: [
        .macOS(.v10_15)
    ],
    dependencies: [],
    targets: [
        .target(
            name: "CLame",
            exclude: ["COPYING"],
            cSettings: [.define("HAVE_CONFIG_H"), .headerSearchPath("lib")]
        ),
        .target(
            name: "CFLAC",
            exclude: ["COPYING.Xiph", "lib/deduplication"],
            cSettings: [.define("HAVE_CONFIG_H"), .define("FLAC__NO_DLL"), .headerSearchPath("lib")]
        ),
        .target(
            name: "LiveStemPlayer",
            dependencies: ["CLame", "CFLAC"]
        )
    ]
)
