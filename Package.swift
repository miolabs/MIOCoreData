// swift-tools-version:6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import CompilerPluginSupport

let package = Package(
    name: "MIOCoreData",
    platforms: [
        .iOS( .v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "CoreDataSwift", targets: ["CoreDataSwift"]),
        .library(name: "MIOCoreData", targets: ["MIOCoreData"]),
        .library(name: "MIOCoreDataMacros", targets: ["MIOCoreDataMacros"]),
    ],
    dependencies: [
        // Dependencies declare other packages that this package depends on.
        // .package(url: /* package url */, from: "1.0.0"),
        // TEMP-LOCAL: wasm spike — local MIOCore has WASI gates; restore the github URL before committing
        .package( url: "https://github.com/miolabs/MIOCore.git", from: "2.0.4" ),
        .package( url: "https://github.com/apple/swift-argument-parser", from: "1.5.0" ),
        .package( url: "https://github.com/miolabs/MIOCoreDataTools.git", branch: "main" ),
        .package( url: "https://github.com/apple/swift-syntax.git", from: "509.0.0" )
    ],
    targets: [
        .target(
            name: "CoreDataSwift",
            dependencies: [
                .product(name: "MIOCore", package: "MIOCore"),
                .product(name: "MIOCoreLogger", package: "MIOCore"),
            ]
        ),
        .target(
            name: "MIOCoreData",
            dependencies: [
                "CoreDataSwift",
                .product(name: "MIOCore", package: "MIOCore"),
                .product(name: "MIOCoreLogger", package: "MIOCore"),
            ]
    //        swiftSettings: [ .define( "APPLE_CORE_DATA" ) ]
        ),
        .target(
            name: "TestModel",
            dependencies: ["MIOCoreData"],
            path: "Tests/TestModel",
            plugins: [ .plugin( name: "ModelBuilderPlugin", package: "MIOCoreDataTools" ) ]
        ),
        .testTarget(
            name: "MIOCoreDataTests",
            dependencies: ["MIOCoreData", "TestModel"]
        ),
        .testTarget(
            name: "AppleCoreDataTests"
        ),
        .macro(
            name: "MIOCoreDataMacrosPlugin",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ]
        ),
        .target(
            name: "MIOCoreDataMacros",
            dependencies: ["MIOCoreDataMacrosPlugin"]
        ),
        .testTarget(
            name: "MIOCoreDataMacrosTests",
            dependencies: [
                "MIOCoreDataMacros",
                "MIOCoreDataMacrosPlugin",
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ]
        )
    ]
)
