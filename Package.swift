// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TraceScoutMobile",
    platforms: [.iOS(.v13), .macOS(.v11)],
    products: [.library(name: "TraceScoutMobile", targets: ["TraceScoutMobile"])],
    targets: [
        .target(name: "TraceScoutMobile", resources: [.process("PrivacyInfo.xcprivacy")]),
    ]
)
