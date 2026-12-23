// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Macubernetes",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "Macubernetes", targets: ["Macubernetes"])],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.44.0"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.9.0")
    ],
    targets: [
        .executableTarget(name: "Macubernetes", dependencies: ["Transport", "SwiftTerm"]),
        .target(name: "Transport", dependencies: [
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2Posix", package: "grpc-swift-nio-transport")
        ])
    ],
    swiftLanguageModes: [.v5]
)
