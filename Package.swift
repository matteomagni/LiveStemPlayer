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
            name: "COgg",
            exclude: ["COPYING.ogg", "COPYING.opus", "COPYING.opusfile", "COPYING.vorbis"],
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("lib"),
                .headerSearchPath("lib/inc"),
                .headerSearchPath("lib/opus"),
                .headerSearchPath("lib/opus/celt"),
                .headerSearchPath("lib/opus/silk")
            ]
        ),
        .target(
            name: "LiveStemPlayer",
            dependencies: ["CLame", "CFLAC", "COgg"]
        )
    ]
)
