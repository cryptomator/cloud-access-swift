//
//  LocalFileChunksTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 29.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class LocalFileChunksTests {
		private let tmpDirURL: URL

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		@Test
		func chunksTileFile() throws {
			let chunks = try makeChunks(content: "0123456789")

			let contents = try [0, 4, 8].map { try content(of: chunks.chunk(at: $0, maxLength: 4)) }

			#expect(contents == ["0123", "4567", "89"])
		}

		/// Dropbox continues from an offset that it corrects, which can lie before the chunk that was read last.
		@Test
		func chunkAtEarlierOffsetReturnsItsRange() throws {
			let chunks = try makeChunks(content: "0123456789")
			_ = try content(of: chunks.chunk(at: 0, maxLength: 4))
			_ = try content(of: chunks.chunk(at: 4, maxLength: 4))

			#expect(try content(of: chunks.chunk(at: 2, maxLength: 4)) == "2345")
		}

		@Test
		func fileTruncatedBeforeChunkThrows() throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let chunks = try LocalFileChunks(LocalUploadFile(localURL))
			let temporaryFiles = try uuidNamedTemporaryFiles()
			_ = try content(of: chunks.chunk(at: 0, maxLength: 4))
			try truncateLocalFile(at: localURL, toLength: 6)

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try chunks.chunk(at: 4, maxLength: 4) }
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// A grown file fills every chunk, so only its length shows the growth, at the chunk before which it grew.
		@Test(arguments: [(maxLength: Int64(4), offset: Int64(0)), (4, 4), (4, 8), (16, 0)])
		func fileGrownBeforeChunkThrows(maxLength: Int64, offset: Int64) throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let chunks = try LocalFileChunks(LocalUploadFile(localURL))
			let temporaryFiles = try uuidNamedTemporaryFiles()
			try appendToLocalFile(at: localURL, content: "A")

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try chunks.chunk(at: offset, maxLength: maxLength) }
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		/// The file is truncated behind the read position after the final chunk's last byte was read, so the chunk itself is complete.
		@Test
		func fileTruncatedDuringFinalChunkThrows() throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "0123456789")
			let chunks = try LocalFileChunks(LocalUploadFile(localURL))
			let temporaryFiles = try uuidNamedTemporaryFiles()

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) {
				try chunks.chunk(at: 8, maxLength: 4) { _ in
					try? truncateLocalFile(at: localURL, toLength: 5)
				}
			}
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		@Test
		func observerSeesEveryByteOfChunkLargerThanBuffer() throws {
			let data = Data((0 ..< HTTPClientSupport.temporaryFileBufferLength * 2 + 7).map { UInt8($0 % 251) })
			let chunks = try LocalFileChunks(LocalUploadFile(makeLocalFile(in: tmpDirURL, data: data)))
			var observations = [Data]()

			let chunk = try chunks.chunk(at: 3, maxLength: Int64(data.count)) { observations.append($0) }
			defer {
				try? FileManager.default.removeItem(at: chunk.url)
			}

			#expect(observations.count > 1)
			#expect(observations.allSatisfy { $0.count <= HTTPClientSupport.temporaryFileBufferLength })
			#expect(observations.reduce(Data(), +) == data.dropFirst(3))
			#expect(try Data(contentsOf: chunk.url) == data.dropFirst(3))
			#expect(chunk.length == Int64(data.count - 3))
		}

		@Test
		func chunkOfEmptyFileIsEmptyFile() throws {
			let chunks = try makeChunks(content: "")

			let chunk = try chunks.chunk(at: 0, maxLength: 1)
			defer {
				try? FileManager.default.removeItem(at: chunk.url)
			}

			#expect(chunk.length == 0)
			#expect(try Data(contentsOf: chunk.url).isEmpty)
		}

		@Test
		func chunkOfEmptyFileThatGrewThrows() throws {
			let localURL = try makeLocalFile(in: tmpDirURL, content: "")
			let chunks = try LocalFileChunks(LocalUploadFile(localURL))
			let temporaryFiles = try uuidNamedTemporaryFiles()
			try appendToLocalFile(at: localURL, content: "A")

			#expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try chunks.chunk(at: 0, maxLength: 1) }
			#expect(try temporaryFiles == uuidNamedTemporaryFiles())
		}

		@Test
		func copyingChunkKeepsNoChunkInMemory() throws {
			try expectFileNotKeptInMemory(in: tmpDirURL) { fileURL in
				let chunk = try LocalFileChunks(LocalUploadFile(fileURL)).chunk(at: 0, maxLength: .max)
				try FileManager.default.removeItem(at: chunk.url)
			}
		}

		// MARK: - Helpers

		private func makeChunks(content: String) throws -> LocalFileChunks {
			return try LocalFileChunks(LocalUploadFile(makeLocalFile(in: tmpDirURL, content: content)))
		}

		/// Returns the chunk's content and deletes its temporary file.
		private func content(of chunk: LocalFileChunk) throws -> String {
			defer {
				try? FileManager.default.removeItem(at: chunk.url)
			}
			let data = try Data(contentsOf: chunk.url)
			#expect(chunk.length == Int64(data.count))
			return try #require(String(bytes: data, encoding: .utf8))
		}
	}
}
