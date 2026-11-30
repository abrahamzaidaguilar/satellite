// swift-tools-version: 5.9
import Foundation
import PackageDescription

/// The Chromium Embedded Framework distribution, fetched (and its C++ wrapper built) by scripts/fetch-cef.sh.
let cef = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Vendor/cef").path

/// Flags CEF's own CMake builds its wrapper with; code that includes CEF headers is built the same way. The wrapper
/// is a Release build, so NDEBUG is always set: CEF's headers declare debug-only members otherwise, which the
/// wrapper doesn't have.
let cefCxx: [CXXSetting] = [
    .define("NDEBUG"),
    .unsafeFlags(["-I", cef, "-fno-rtti", "-fno-exceptions", "-fobjc-arc", "-Wno-deprecated-declarations"]),
]
let cefLink: [LinkerSetting] = [
    .unsafeFlags(["-L", cef + "/build/libcef_dll_wrapper", "-lcef_dll_wrapper"]),
    .linkedFramework("AppKit"),
]

let package = Package(
    name: "Satellite",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The terminal emulator behind terminal panes (MIT). Pinned to an exact version, so it only changes when
        // this line does; see THIRD_PARTY_NOTICES.md.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.1"),
    ],
    targets: [
        // Satellite's bridge to CEF (Objective-C++), used from Swift.
        .target(
            name: "CEFKit",
            path: "Sources/CEFKit",
            cxxSettings: cefCxx,
            linkerSettings: cefLink),
        // The executable of Chromium's subprocesses, bundled as "Satellite Helper*.app".
        .executableTarget(
            name: "SatelliteHelper",
            path: "Sources/SatelliteHelper",
            cxxSettings: cefCxx,
            linkerSettings: cefLink),
        .executableTarget(
            name: "Satellite",
            dependencies: ["CEFKit", .product(name: "SwiftTerm", package: "SwiftTerm")],
            path: "Sources/Satellite"),
    ],
    cxxLanguageStandard: .cxx20
)
