// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "VoiceDictate",
    platforms: [.macOS(.v14)],
    dependencies: [
        // On-device Parakeet speech-to-text (Core ML / Neural Engine). Pinned to the
        // revision benchmarked in the local-model bakeoff. traits: [] skips the
        // TTS/text-processing extras we don't need.
        .package(url: "https://github.com/FluidInference/FluidAudio.git",
                 revision: "fc5c5f0", traits: []),
    ],
    targets: [
        .target(
            name: "COrtSpeaker",
            path: "Sources/COrtSpeaker",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I/opt/homebrew/opt/onnxruntime/include/onnxruntime"]),
            ]
        ),
        .executableTarget(
            name: "VoiceDictate",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                "COrtSpeaker",
            ],
            path: "Sources/VoiceDictate",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .unsafeFlags([
                    "-L/opt/homebrew/opt/onnxruntime/lib",
                    "-lonnxruntime",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/opt/onnxruntime/lib",
                ]),
            ]
        ),
        .testTarget(
            name: "VoiceDictateTests",
            dependencies: ["VoiceDictate"],
            path: "Tests/VoiceDictateTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
