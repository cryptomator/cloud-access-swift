//
//  LocalFileReaderTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class LocalFileReaderTests {
		private let tmpDirURL: URL

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func buffersTileFile() throws {
			let reader = try LocalFileReader(LocalUploadFile(makeLocalFile(in: tmpDirURL, content: "0123456789")))

			let buffers = try [reader.next(maxLength: 4), reader.next(maxLength: 5), reader.next(maxLength: 4), reader.next(maxLength: 4)]

			#expect(buffers == [Data("0123".utf8), Data("45678".utf8), Data("9".utf8), nil])
		}

		@Test
		func emptyFileHasNoBuffer() throws {
			let reader = try LocalFileReader(LocalUploadFile(makeLocalFile(in: tmpDirURL, content: "")))

			#expect(try reader.next(maxLength: 4) == nil)
		}

		@Test(arguments: ["", "0123", "01234567"])
		func fileGrownAfterMeasuringThrows(content: String) throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: content)
			let reader = try LocalFileReader(LocalUploadFile(localURL))
			try appendToLocalFile(at: localURL, content: "A")

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try reader.next(maxLength: 4) }
		}

		/// The first truncation leaves the second buffer incomplete, and the second one lies behind the read position.
		@Test(arguments: [UInt64(6), 2])
		func fileTruncatedBetweenBuffersThrows(length: UInt64) throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let reader = try LocalFileReader(LocalUploadFile(localURL))
			_ = try reader.next(maxLength: 4)
			try truncateLocalFile(at: localURL, toLength: length)

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try reader.next(maxLength: 4) }
		}
	}
}
