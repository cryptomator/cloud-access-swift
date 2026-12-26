//
//  SMBTransferTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	final class SMBTransferTests {
		private let tmpDirURL: URL
		private let server = SMBServerFake()
		private let target = CloudPath("/target")

		private var downloadURL: URL {
			return tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
		}

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Round Trip

		@Test(arguments: SMBServerProfile.allCases, [0, 1, 700_000])
		func uploadedFileIsDownloadedUnchanged(profile: SMBServerProfile, length: Int) async throws {
			let server = SMBServerFake(profile)
			server.withTree { _ = $0.addFolder("d") }
			let provider = try server.makeProvider()
			let content = Data((0 ..< length).map { UInt8(truncatingIfNeeded: $0 ^ $0 >> 8) })
			let cloudPath = CloudPath("/d/ü.bin")

			let uploaded = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, data: content), to: cloudPath, mode: .createOnly, progress: nil, onTaskCreation: nil)
			let downloaded = try await provider.downloadFile(from: cloudPath, to: downloadURL, progress: nil, onTaskCreation: nil)

			#expect(try Data(contentsOf: downloadURL) == content)
			#expect(uploaded == downloaded.replacingVersion(with: nil))
			#expect(downloaded.version != nil)
			#expect(try await provider.fetchItemMetadata(at: cloudPath) == downloaded)
			#expect(server.paths == ["d\\", "d\\ü.bin"])
			#expect(server.openPaths.isEmpty)
		}

		/// The server takes only a part of each block.
		@Test
		func shortWritesAreContinued() async throws {
			server.maxWrittenCount = 1000
			let content = Data((0 ..< 5500).map { UInt8(truncatingIfNeeded: $0 * 7) })

			_ = try await server.makeProvider().uploadFile(from: makeLocalFile(in: tmpDirURL, data: content), to: target, mode: .createOnly)

			#expect(server.withTree { $0.node(at: "target")?.content } == content)
		}

		@Test
		func writeWithoutProgressFailsUpload() async throws {
			server.maxWrittenCount = 0

			try await expectFailedUpload(SMBError.unexpectedResponse)
		}

		@Test
		func surplusOfReplyFailsTransfer() async throws {
			server.withTree { _ = $0.addFile("other") }
			server.surplusCount = 1

			await #expect(throws: SMBError.unexpectedResponse) { try await self.server.makeProvider().downloadFile(from: CloudPath("/other"), to: self.downloadURL) }
			server.withTree { $0.remove("other") }
			try await expectFailedUpload(SMBError.unexpectedResponse)
		}

		@Test(arguments: [SMBStatus.diskFull, .quotaExceeded])
		func missingSpaceThrowsQuotaInsufficientAndLeavesNoFile(status: SMBStatus) async throws {
			server.reactOnce(to: { $0.step == .write }, with: { _ in .fail(status) })

			try await expectFailedUpload(CloudProviderError.quotaInsufficient)
		}

		@Test
		func localFileThatGrowsIsNotUploaded() async throws {
			let localURL = try makeLocalFile(in: tmpDirURL)
			server.reactOnce(to: { $0.step == .create }, with: { _ in
				try? appendToLocalFile(at: localURL, content: "more")
				return .proceed
			})

			try await expectFailedUpload(CloudProviderError.uploadSourceSizeMismatch, from: localURL)
		}

		// MARK: - Cancellation

		/// The temporary file is marked in any case. After the request during which the upload is cancelled, only the one that closes the file follows.
		@Test(arguments: [(SMBRequestRecord.Operation.Step.create, 600_000, SMBRequestRecord.Operation.Step.mark), (.mark, 600_000, .mark), (.write, 600_000, .write), (.write, 1000, .write), (.flush, 1000, .flush), (.identify, 1000, .identify)])
		func cancelledUploadLeavesNothing(step: SMBRequestRecord.Operation.Step, length: Int, lastStep: SMBRequestRecord.Operation.Step) async throws {
			server.withTree { _ = $0.addFile("target", "old") }
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<CloudItemMetadata>()
			server.reactOnce(to: { $0.step == step }, with: { _ in
				canceller.cancel()
				return .proceed
			})
			let localURL = try makeLocalFile(in: tmpDirURL, data: Data(count: length))
			let upload = canceller.start { [target] in try await provider.uploadFile(from: localURL, to: target, mode: .replace) }

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: upload) }

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
			#expect(server.openPaths.isEmpty)
			#expect(server.openConnectionCount == 1)
			#expect(server.operations.dropLast().last?.step == lastStep)
		}

		/// The connection ends after the check of the target, so the upload signs in again for its temporary file.
		@Test
		func uploadCancelledDuringLoginCreatesNoTemporaryFile() async throws {
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<CloudItemMetadata>()
			server.withTree { _ = $0.addFile("target", "old") }
			server.dropOnce(at: { $0 == .close("target") }, isApplied: true, beforeReconnect: { _ in canceller.cancel() })
			let localURL = try makeLocalFile(in: tmpDirURL)
			let upload = canceller.start { [target] in try await provider.uploadFile(from: localURL, to: target, mode: .replace) }

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: upload) }

			#expect(server.connectionCount == 2)
			#expect(!server.operations.contains { $0.step == .create })
		}

		@Test
		func cancelledDownloadClosesFile() async throws {
			server.withTree { _ = $0.addFile("target", data: Data(count: 600_000)) }
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<CloudItemMetadata>()
			server.reactOnce(to: { $0 == .read("target") }, with: { _ in
				canceller.cancel()
				return .proceed
			})
			let download = canceller.start { [target, downloadURL] in try await provider.downloadFile(from: target, to: downloadURL) }

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: download) }

			#expect(server.openPaths.isEmpty)
			#expect(server.openConnectionCount == 1)
			#expect(!FileManager.default.fileExists(atPath: downloadURL.path))
		}

		// MARK: - Changed Files

		@Test(arguments: [FileChange.size, .modificationTime, .changeTime, .truncation])
		func fileThatChangesOnceIsDownloadedAgain(change: FileChange) async throws {
			server.withTree { _ = $0.addFile("target", data: Data(repeating: 1, count: 600_000)) }
			server.reactOnce(to: { $0 == .read("target") }, with: { server in
				server.withTree { $0.node(at: "target").map { node in change.apply(to: node, in: server.tree) } }
				return .proceed
			})

			let metadata = try await server.makeProvider().downloadFile(from: target, to: downloadURL)

			let (content, date) = server.withTree { ($0.node(at: "target")?.content, $0.node(at: "target").flatMap { SMBFileTime(rawValue: $0.lastWriteTime).date }) }
			#expect(try Data(contentsOf: downloadURL) == content)
			#expect(metadata.lastModifiedDate == date)
			#expect(server.operations.count { $0 == .open("target") } == 2)
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func fileThatKeepsChangingFailsDownload() async {
			server.withTree { _ = $0.addFile("target") }
			server.react = { request, server in
				if request.operation == .read("target") {
					server.withTree { $0.modify("target", UUID().uuidString) }
				}
				return .proceed
			}

			await #expect(throws: SMBError.fileChangedDuringDownload) { try await self.server.makeProvider().downloadFile(from: self.target, to: self.downloadURL) }

			#expect(server.operations.count { $0 == .open("target") } == 2)
			#expect(!FileManager.default.fileExists(atPath: downloadURL.path))
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func downloadStartsOverAfterDrop() async throws {
			let content = Data((0 ..< 600_000).map { UInt8(truncatingIfNeeded: $0 / 3) })
			server.withTree { _ = $0.addFile("target", data: content) }
			server.reactOnce(to: { $0 == .query("target", .networkOpen) }, with: { _ in .cut(applied: false) })

			_ = try await server.makeProvider().downloadFile(from: target, to: downloadURL)

			#expect(try Data(contentsOf: downloadURL) == content)
			#expect(server.connectionCount == 2)
		}

		// MARK: - Progress

		@Test
		func downloadProgressCountsConfirmedBytesAlsoWhenStartingOver() async throws {
			server.withTree { _ = $0.addFile("target", data: Data(count: 600_000)) }
			let progress = Progress()
			let samples = OSAllocatedUnfairLock(initialState: [Double]())
			server.react = { request, server in
				guard request.operation == .read("target") else {
					return .proceed
				}
				let count = samples.withLock { samples in
					samples.append(progress.fractionCompleted)
					return samples.count
				}
				if count == 3 {
					server.withTree { $0.node(at: "target")?.changeTime += 1 }
				}
				return .proceed
			}

			_ = try await server.makeProvider().downloadFile(from: target, to: downloadURL, progress: progress, onTaskCreation: nil)

			let fractions = samples.withLock { $0 }
			#expect(fractions.count == 6)
			#expect(fractions[0] == 0)
			#expect(fractions[1] > 0.3 && fractions[2] > 0.8 && fractions[2] < 1)
			// All bytes of the first attempt are half of what is transferred in the end.
			#expect(fractions[3] > 0.45 && fractions[3] < 0.55)
			#expect(fractions[5] > fractions[4] && fractions[5] < 1)
			#expect(progress.isFinished)
		}

		/// A server can claim any size, also when the download starts over.
		@Test
		func progressOfImpossibleSizeDoesNotOverflow() {
			let progress = Progress()
			let counter = SMBTransferProgress(progress)

			counter.start(length: UInt64(Int.max))
			counter.add(1)
			counter.start(length: UInt64(Int.max))

			#expect(progress.totalUnitCount == .max)
			#expect(progress.completedUnitCount == 1)
		}

		@Test
		func uploadProgressStaysIncompleteUntilCommit() async throws {
			server.withTree { _ = $0.addFile("target") }
			let progress = Progress()
			let samples = OSAllocatedUnfairLock(initialState: [Double]())
			server.react = { request, server in
				switch request.operation {
				case .write:
					samples.withLock { $0.append(progress.fractionCompleted) }
				case .unmark:
					samples.withLock { $0.append(progress.fractionCompleted) }
					server.withTree { _ = $0.openForOtherClient("target") }
				default:
					break
				}
				return .proceed
			}
			let localURL = try makeLocalFile(in: tmpDirURL, data: Data(count: 600_000))

			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await self.server.makeProvider().uploadFile(from: localURL, to: self.target, mode: .replace, progress: progress, onTaskCreation: nil) }

			let fractions = samples.withLock { $0 }
			#expect(fractions[0] == 0)
			#expect(fractions[1] > 0.3 && fractions[1] < 0.6)
			#expect(fractions[3] > 0.99 && fractions[3] < 1)
			#expect(!progress.isFinished)
		}

		// MARK: - Helpers

		/// Expects the upload to a free name to fail and to delete its temporary file, although the connection stays open.
		private func expectFailedUpload(_ error: some Error & Equatable, from localURL: URL? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws {
			let provider = try server.makeProvider()
			let localURL = try localURL ?? makeLocalFile(in: tmpDirURL)

			await #expect(throws: error, sourceLocation: sourceLocation) { try await provider.uploadFile(from: localURL, to: self.target, mode: .createOnly) }

			withExtendedLifetime(provider) {
				#expect(server.paths.isEmpty, sourceLocation: sourceLocation)
				#expect(server.openPaths.isEmpty, sourceLocation: sourceLocation)
			}
		}
	}
}

enum FileChange {
	case size
	case modificationTime
	case changeTime
	case truncation

	func apply(to node: SMBNodeFake, in tree: SMBTreeFake) {
		switch self {
		case .size:
			node.content.append(2)
		case .modificationTime:
			node.lastWriteTime += 1
		case .changeTime:
			node.changeTime += 1
		case .truncation:
			node.content = Data(repeating: 3, count: 10)
			tree.touch(node)
		}
	}
}
