// swift-tools-version: 6.2
// Stand-in for Xcode's PreviewsMacros compiler plugin, used only when building with the
// Command Line Tools (which do not ship it). Dependencies such as KeyboardShortcuts use
// SwiftUI's #Preview, and without this plugin the build stops with
// "plugin for module 'PreviewsMacros' not found". The stub expands #Preview to nothing,
// which is what a non-Xcode build needs anyway. See Scripts/swiftpm_clt_flags.sh.
import PackageDescription

let package = Package(
    name: "PreviewsMacrosStub",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "PreviewsMacros", targets: ["PreviewsMacros"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-syntax", from: "600.0.1"),
    ],
    targets: [
        .executableTarget(
            name: "PreviewsMacros",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ]),
    ])
