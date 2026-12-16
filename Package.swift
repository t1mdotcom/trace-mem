// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "trace-mem",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "TraceMem",
            path: "Sources/TraceMem",
            // Deprecated API is an error: `AnalyzerInput.buffer` (deprecated in 27) trapped on macOS 27.3 (B25, V41).
            swiftSettings: [.swiftLanguageMode(.v6), .treatWarning("DeprecatedDeclaration", as: .error)]
        ),
        .testTarget(name: "TraceMemTests", dependencies: ["TraceMem"]),
    ]
)
