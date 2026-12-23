// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Tursora",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.15.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6"),
    ],
    targets: [
        // The whole application. Its only public API is TursoraApp.run().
        .target(
            name: "TursoraKit",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            linkerSettings: [.linkedFramework("Quartz"), .linkedFramework("QuickLookThumbnailing")]
        ),
        // What ships.
        .executableTarget(
            name: "Tursora",
            dependencies: ["TursoraKit"],
            linkerSettings: [
                // The packaged executable loads Sparkle from Contents/Frameworks.
                // SwiftPM also supplies its own build-directory rpath for bare runs.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        // The in-app smoke test: the same application, driven by its suites.
        // Debug only, since @testable needs a module built for testing.
        .executableTarget(name: "TursoraSmokeTests", dependencies: ["TursoraKit"]),
    ]
)
