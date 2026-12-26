// swift-tools-version:6.2

//
//  Package.swift
//  CryptomatorCloudAccess
//
//  Created by Philipp Schmid on 24.09.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import PackageDescription

var swiftSettings: [SwiftSetting] = [
	.enableUpcomingFeature("NonisolatedNonsendingByDefault")
]

// CI sets CLOUD_ACCESS_WARNINGS_AS_ERRORS=1 to fail on any compiler warning in the package's own targets. The setting is gated because Xcode app projects that consume a package carrying it unconditionally are reported to fail with conflicting `-warnings-as-errors` and `-suppress-warnings` options (Xcode 26.x).
// Toggling the variable needs a clean build.
if Context.environment["CLOUD_ACCESS_WARNINGS_AS_ERRORS"] == "1" {
	swiftSettings.append(.treatAllWarnings(as: .error))
}

let package = Package(
	name: "CryptomatorCloudAccess",
	platforms: [
		.iOS(.v17)
	],
	products: [
		.library(name: "CryptomatorCloudAccess", targets: ["CryptomatorCloudAccess"]),
		.library(name: "CryptomatorCloudAccessCore", targets: ["CryptomatorCloudAccessCore"]),
		.library(name: "CryptomatorCloudAccessSFTP", targets: ["CryptomatorCloudAccessSFTP"])
	],
	dependencies: [
		.package(url: "https://github.com/AzureAD/microsoft-authentication-library-for-objc.git", .upToNextMinor(from: "2.19.2")),
		.package(url: "https://github.com/cryptomator/cryptolib-swift.git", .upToNextMinor(from: "3.1.0")),
		.package(url: "https://github.com/CocoaLumberjack/CocoaLumberjack.git", .upToNextMinor(from: "3.10.0")),
		.package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMinor(from: "7.12.0")),
		.package(url: "https://github.com/openid/AppAuth-iOS.git", .upToNextMinor(from: "3.1.0")),
		.package(url: "https://github.com/cryptomator/JOSESwift.git", exact: "3.0.0-cryptomator.2"),
		.package(url: "https://github.com/cryptomator/libssh2-swiftpm.git", .upToNextMinor(from: "0.1.0"))
	],
	targets: [
		.target(
			name: "CryptomatorCloudAccessCore",
			dependencies: [
				.product(name: "AppAuthCore", package: "AppAuth-iOS"),
				.product(name: "CocoaLumberjackSwift", package: "CocoaLumberjack"),
				.product(name: "CryptomatorCryptoLib", package: "cryptolib-swift"),
				.product(name: "GRDB", package: "GRDB.swift"),
				.product(name: "JOSESwift", package: "JOSESwift"),
				.product(name: "MSAL", package: "microsoft-authentication-library-for-objc")
			],
			swiftSettings: swiftSettings
		),
		.target(
			name: "CryptomatorCloudAccess",
			dependencies: ["CryptomatorCloudAccessCore", .product(name: "AppAuth", package: "AppAuth-iOS")],
			swiftSettings: swiftSettings
		),
		.target(
			name: "CryptomatorCloudAccessSFTP",
			dependencies: [
				"CryptomatorCloudAccessCore",
				.product(name: "CLibSSH2", package: "libssh2-swiftpm")
			],
			swiftSettings: swiftSettings
		),
		.target(
			name: "CryptomatorCloudAccessTestSupport",
			path: "Tests/CryptomatorCloudAccessTestSupport",
			swiftSettings: swiftSettings
		),
		.testTarget(
			name: "CryptomatorCloudAccessTests",
			dependencies: [
				"CryptomatorCloudAccess",
				"CryptomatorCloudAccessCore",
				"CryptomatorCloudAccessSFTP",
				"CryptomatorCloudAccessTestSupport",
				.product(name: "AppAuth", package: "AppAuth-iOS"),
				.product(name: "CocoaLumberjackSwift", package: "CocoaLumberjack"),
				.product(name: "CryptomatorCryptoLib", package: "cryptolib-swift"),
				.product(name: "GRDB", package: "GRDB.swift"),
				.product(name: "JOSESwift", package: "JOSESwift"),
				.product(name: "MSAL", package: "microsoft-authentication-library-for-objc")
			],
			resources: [
				.process("WebDAV/AuthenticatorResponses"),
				.process("WebDAV/ClientTestResponses"),
				.process("WebDAV/PropfindTestRequests")
			],
			swiftSettings: swiftSettings
		),
		.testTarget(
			name: "CryptomatorCloudAccessIntegrationTests",
			dependencies: [
				"CryptomatorCloudAccessCore",
				"CryptomatorCloudAccessSFTP",
				"CryptomatorCloudAccessTestSupport",
				.product(name: "CLibSSH2", package: "libssh2-swiftpm"),
				.product(name: "CryptomatorCryptoLib", package: "cryptolib-swift"),
				.product(name: "MSAL", package: "microsoft-authentication-library-for-objc")
			],
			exclude: ["README.md"],
			swiftSettings: swiftSettings
		)
	],
	swiftLanguageModes: [.v6]
)
