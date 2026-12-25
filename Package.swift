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
        .target(name: "CSharedFrames"),
        .target(name: "ConnectionKit", dependencies: ["CCryptoBoringSSL", "CSharedFrames"]),
        .executableTarget(name: "YaoChuang", dependencies: ["ConnectionKit"]),
        .executableTarget(name: "Checks", dependencies: ["ConnectionKit"], path: "Tests/ConnectionKitTests")
    ],
    cxxLanguageStandard: .cxx17
)
