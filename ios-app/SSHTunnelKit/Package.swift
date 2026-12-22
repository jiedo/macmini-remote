// swift-tools-version:5.9
import PackageDescription

// The C/C++ sources are symlinks into pad-app, so both clients run the same tunnel, libssh2 and mbedTLS.
let package = Package(
    name: "SSHTunnelKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "SSHTunnelKit", targets: ["SSHTunnelKit"])],
    targets: [
        .target(
            name: "CMbedCrypto",
            exclude: ["library/CMakeLists.txt", "library/Makefile"],
            cSettings: [.headerSearchPath("library")]
        ),
        .target(
            name: "CLibssh2",
            dependencies: ["CMbedCrypto"],
            exclude: [
                "src/CMakeLists.txt", "src/Makefile.am", "src/Makefile.in", "src/Makefile.inc",
                "src/libssh2.rc", "src/libssh2_config.h.in", "src/libssh2_config_cmake.h.in"
            ],
            cSettings: [
                .headerSearchPath("src"), .headerSearchPath("config"),
                .define("HAVE_CONFIG_H"), .define("LIBSSH2_MBEDTLS")
            ]
        ),
        .target(name: "CSSHTunnel", dependencies: ["CLibssh2", "CMbedCrypto"]),
        .target(name: "SSHTunnelKit", dependencies: ["CSSHTunnel"]),
        .testTarget(name: "SSHTunnelKitTests", dependencies: ["SSHTunnelKit"])
    ],
    cxxLanguageStandard: .cxx17
)
