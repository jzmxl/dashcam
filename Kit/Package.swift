// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "DashKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "DashKit", targets: ["DashKit"])],
    targets: [
        .target(name: "DashKit"),
        .testTarget(name: "DashKitTests", dependencies: ["DashKit"]),
    ]
)
