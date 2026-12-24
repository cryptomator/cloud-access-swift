//
//  DropboxContentHashTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 24.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class DropboxContentHashTests {
		private let tmpDirURL: URL

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		/// The hashes were computed with Python's `hashlib`.
		@Test(arguments: [
			(0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
			(4_194_304, "907a506cf5e706bda5c7a29b43c9c65d8344bd2fa2f22339b359c214812af5a1"),
			(4_194_305, "5f858b62ccd88447586305aec6fd53c96747cfebf527cbba129a6dfed47d9624")
		])
		func hashesBlocksOfFile(length: Int, expectedHash: String) throws {
			let fileURL = try makeLocalFile(in: tmpDirURL, named: "file", data: Data(repeating: UInt8(ascii: "a"), count: length))

			#expect(try DropboxContentHash.hash(ofFileAt: fileURL) == expectedHash)
		}

		@Test
		func hashingKeepsNoFileInMemory() throws {
			try expectFileNotKeptInMemory(in: tmpDirURL) { _ = try DropboxContentHash.hash(ofFileAt: $0) }
		}
	}
}
