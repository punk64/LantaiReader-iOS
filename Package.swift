// swift-tools-version: 5.9
import PackageDescription
import Foundation

let archive = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/archive").path

let package = Package(
    name: "LantaiCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .systemLibrary(name: "CArchive", path: "Dependencies/CArchive"),
        .target(name: "LantaiCore", dependencies: ["CArchive"], path: "Core",
                swiftSettings: [.unsafeFlags(["-Xcc", "-I" + archive + "/libarchive-3.8.9/libarchive"])],
                linkerSettings: [
                    .unsafeFlags([archive + "/macosx/a/libarchive/libarchive.a",
                                  archive + "/macosx/x/liblzma.a"], .when(platforms: [.macOS])),
                    .linkedLibrary("z"), .linkedLibrary("bz2"), .linkedLibrary("iconv")
                ]),
        .testTarget(name: "LantaiTests", dependencies: ["LantaiCore"], path: "Tests")
    ]
)
