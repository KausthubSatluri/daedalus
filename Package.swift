// swift-tools-version:6.0
import PackageDescription

let root = Context.packageDirectory
let package = Package(
    name: "Altitude",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AltitudeApp", targets: ["AltitudeApp"]),
    ],
    targets: [
        .systemLibrary(name: "CWhisper", path: "Sources/CWhisper"),
        .systemLibrary(name: "CSherpa", path: "Sources/CSherpa"),
        .target(name: "CCatch", path: "Sources/CCatch"),
        .target(
            name: "AltitudeCore",
            dependencies: ["CWhisper", "CSherpa", "CCatch"],
            linkerSettings: [
                .unsafeFlags([
                    "-L\(root)/vendor/whisper/lib", "-L\(root)/vendor/sherpa/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "\(root)/vendor/sherpa/lib",
                    // Weak: if the TTS runtime can't load (e.g. an older OS), the app still launches without speech.
                    "-Xlinker", "-weak-lsherpa-onnx-c-api",
                ]),
                .linkedLibrary("whisper"), .linkedLibrary("ggml"), .linkedLibrary("ggml-base"),
                .linkedLibrary("ggml-cpu"), .linkedLibrary("ggml-metal"), .linkedLibrary("ggml-blas"),
                .linkedLibrary("c++"),
                .linkedFramework("Metal"), .linkedFramework("Accelerate"),
            ]
        ),
        .executableTarget(name: "AltitudeApp", dependencies: ["AltitudeCore"]),
        .executableTarget(name: "altitude-tests", dependencies: ["AltitudeCore"]),
    ],
    swiftLanguageModes: [.v5]
)
