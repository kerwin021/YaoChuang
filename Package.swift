// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "YaoChuang",
    platforms: [.macOS(.v14)],
    targets: [
        // From apple/swift-crypto 4.2.0. Only use its SPAKE2 API.
        .target(name: "CCryptoBoringSSL", path: "Vendor/CCryptoBoringSSL",
                exclude: ["hash.txt", "CMakeLists.txt", "PrivacyInfo.xcprivacy",
                          "crypto/bio/connect.cc", "crypto/bio/socket_helper.cc", "crypto/bio/socket.cc"]),
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.1/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "a2117a9371eae8058cee212525e16c0613b553ab068e66e70642e3b0a3ef9628"),
        .target(name: "CSharedFrames"),
        .target(name: "ConnectionKit", dependencies: ["CCryptoBoringSSL", "CSharedFrames"]),
        .executableTarget(
            name: "YaoChuang", dependencies: ["ConnectionKit", "Sparkle"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .executableTarget(name: "Checks", dependencies: ["ConnectionKit"], path: "Tests/ConnectionKitTests")
    ],
    cxxLanguageStandard: .cxx17
)
