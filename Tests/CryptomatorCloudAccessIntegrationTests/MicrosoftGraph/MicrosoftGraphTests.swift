//
//  MicrosoftGraphTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 16.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

/// The host of a download task's original request and whether it is Graph's `/content`, without the path, which names the account on a content host and would otherwise reach the test log.
private struct RecordedDownload: Sendable {
	let host: String?
	let isThroughGraph: Bool
}

extension IntegrationTests.ProviderSpecific {
	@Suite(.enabled(if: IntegrationBackend.isSelected(.microsoftGraph)))
	struct MicrosoftGraphTests {
		private static let backend = IntegrationBackend(.microsoftGraph, .plain)
		/// The smallest length that Graph allows for a chunk other than the last, which keeps the uploaded file small.
		static let uploadSessionChunkLength = MicrosoftGraphCloudProvider.uploadSessionChunkGranularity
		static let threeChunkFileLength = 2 * uploadSessionChunkLength + 1024

		/// The conformance tests can't tell the download URL from `/content`, because a refused download URL falls back to `/content`.
		@Test
		func fileIsDownloadedFromDownloadURL() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let downloads = OSAllocatedUnfairLock(initialState: [RecordedDownload]())
				let hooks = SplitURLSession.Hooks(willProcessCompletion: { task in
					if task is URLSessionDownloadTask, let url = task.originalRequest?.url {
						downloads.withLock { $0.append(RecordedDownload(host: url.host(), isThroughGraph: url.path.hasSuffix("/content"))) }
					}
				})
				let client = try MicrosoftGraphHTTPClient(tokenSource: SharedCredentials.microsoftGraph.get().tokenSource, configuration: MicrosoftGraphHTTPClient.foregroundConfiguration(), metadataConfiguration: nil, hooks: hooks)
				let provider = try MicrosoftGraphCloudProvider(client: client)
				let cloudPath = try await context.makeSandbox().appendingPathComponent("file.txt")

				try await expectUploadRoundTrips(ofLength: 1024, to: cloudPath, through: provider, in: context)

				let recordedDownloads = downloads.withLock { $0 }
				#expect(!recordedDownloads.contains { $0.isThroughGraph })
				#expect(recordedDownloads.contains { $0.host != MicrosoftGraphAPI.host })
			}
		}

		/// Lowers the chunk length of an upload session to 320 KiB, so that a file of 641 KiB is uploaded in three chunks, as a new file and then replacing it.
		@Test
		func fileOfSeveralChunksIsUploaded() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let provider = try MicrosoftGraphCloudProvider(client: .foreground(tokenSource: SharedCredentials.microsoftGraph.get().tokenSource), uploadSessionChunkLength: MicrosoftGraphTests.uploadSessionChunkLength)
				let cloudPath = try await context.makeSandbox().appendingPathComponent("large.bin")
				try await expectUploadRoundTrips(ofLength: MicrosoftGraphTests.threeChunkFileLength, to: cloudPath, through: provider, in: context)
			}
		}

		@Test
		func emptyFileIsUploaded() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let provider = try MicrosoftGraphCloudProvider(credential: SharedCredentials.microsoftGraph.get())
				try await MicrosoftGraphTests.expectEmptyFileUploads(through: provider, in: context)
			}
		}

		@Test
		func uploadFinishesAfterAbandonedSession() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let folder = try await MicrosoftGraphTests.makeFolder(in: context)
				try await folder.expectUploadAfterAbandonedSession()
			}
		}

		@Test
		func takenNameIsRefused() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let folder = try await MicrosoftGraphTests.makeFolder(in: context)
				try await folder.expectTakenNameIsRefused()
			}
		}

		@Test
		func cancelledSessionLeavesNameAsItWas() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let folder = try await MicrosoftGraphTests.makeFolder(in: context)
				try await folder.expectCancelledSessionLeavesNameAsItWas()
			}
		}

		@Test
		func cancellingFinishedSessionKeepsFile() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let folder = try await MicrosoftGraphTests.makeFolder(in: context)
				try await folder.expectCancellingFinishedSessionKeepsFile()
			}
		}

		@Test
		func conditionalSessionKeepsChangedFile() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				let folder = try await MicrosoftGraphTests.makeFolder(in: context)
				try await folder.expectConditionalSessionKeepsChangedFile()
			}
		}

		@Test
		func versionSavedDuringUploadSessionIsKept() async throws {
			try await withIntegrationFixture(MicrosoftGraphTests.backend) { context in
				try await MicrosoftGraphTests.expectChunkedUploadToLoseRace(tokenSource: SharedCredentials.microsoftGraph.get().tokenSource, driveIdentifier: nil, in: context)
			}
		}

		static func expectChunkedUploadToLoseRace(tokenSource: any BearerTokenSource, driveIdentifier: String?, in context: IntegrationTestContext) async throws {
			try await CryptomatorCloudAccessIntegrationTests.expectChunkedUploadToLoseRace(ofLength: threeChunkFileLength, in: context) { hooks in
				let client = MicrosoftGraphHTTPClient(tokenSource: tokenSource, configuration: MicrosoftGraphHTTPClient.foregroundConfiguration(), metadataConfiguration: nil, hooks: hooks)
				return try MicrosoftGraphCloudProvider(client: client, driveIdentifier: driveIdentifier, uploadSessionChunkLength: uploadSessionChunkLength)
			}
		}

		private static func makeFolder(in context: IntegrationTestContext) async throws -> MicrosoftGraphTestFolder {
			return try await MicrosoftGraphTestFolder(tokenSource: SharedCredentials.microsoftGraph.get().tokenSource, driveIdentifier: nil, context: context)
		}

		/// Uploads an empty file as a new file, and one that replaces a file of 1 KiB, which a round trip of an empty file alone wouldn't show.
		static func expectEmptyFileUploads(through provider: CloudProvider, in context: IntegrationTestContext) async throws {
			let sandbox = try await context.makeSandbox()
			try await expectUploadRoundTrips(ofLength: 0, to: sandbox.appendingPathComponent("new.bin"), through: provider, in: context)
			try await expectUploadRoundTrips(ofLength: 0, initialLength: 1024, to: sandbox.appendingPathComponent("replaced.bin"), through: provider, in: context)
		}
	}
}

/// A folder of one test attempt whose files the test writes and reads through the client, because the provider's lookup would refuse a taken name before Graph does.
struct MicrosoftGraphTestFolder: Sendable {
	private static let chunkLength = IntegrationTests.ProviderSpecific.MicrosoftGraphTests.uploadSessionChunkLength
	private static let fileLength = IntegrationTests.ProviderSpecific.MicrosoftGraphTests.threeChunkFileLength

	private let client: MicrosoftGraphHTTPClient
	private let driveIdentifier: String?
	private let cloudPath: CloudPath
	private let address: MicrosoftGraphAPI.ItemAddress
	private let context: IntegrationTestContext
	/// The status codes that answered the cancellations of upload sessions, which `cancelUploadSession` ignores.
	private let cancellationStatusCodes = OSAllocatedUnfairLock(initialState: [Int?]())

	init(tokenSource: any BearerTokenSource, driveIdentifier: String?, context: IntegrationTestContext) async throws {
		let hooks = SplitURLSession.Hooks(willProcessCompletion: { [cancellationStatusCodes] task in
			if task.originalRequest?.httpMethod == "DELETE" {
				cancellationStatusCodes.withLock { $0.append((task.response as? HTTPURLResponse)?.statusCode) }
			}
		})
		let client = MicrosoftGraphHTTPClient(tokenSource: tokenSource, configuration: MicrosoftGraphHTTPClient.foregroundConfiguration(), metadataConfiguration: nil, hooks: hooks)
		self.client = client
		self.driveIdentifier = driveIdentifier
		self.cloudPath = try await context.makeSandbox()
		self.context = context
		var address = MicrosoftGraphAPI.ItemAddress(driveIdentifier: driveIdentifier, itemIdentifier: "root")
		for name in cloudPath.path.pathSegments() where !name.isEmpty {
			address = try await MicrosoftGraphAPI.ItemAddress(driveIdentifier: driveIdentifier, itemIdentifier: client.child(named: name, in: address).id)
		}
		self.address = address
	}

	/// Leaves an unfinished session at the name, as an upload does whose process ends, and expects a create-only upload to succeed there. A provider with a cold cache reads the file back.
	func expectUploadAfterAbandonedSession() async throws {
		let uploadURL = try await client.createUploadSession(named: "file.bin", in: address, condition: .free)
		try await uploadChunk(to: uploadURL)
		let fileCloudPath = cloudPath.appendingPathComponent("file.bin")
		let data = patternedData(length: MicrosoftGraphTestFolder.fileLength, seed: 1)

		_ = try await makeProvider().uploadFile(from: makeLocalFile(in: context.tmpDirURL, data: data), to: fileCloudPath, mode: .createOnly)

		let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		let metadata = try await makeProvider().downloadFile(from: fileCloudPath, to: downloadURL)
		#expect(metadata.name == "file.bin")
		#expect(try Data(contentsOf: downloadURL) == data, "The download differs from the upload")
	}

	func expectTakenNameIsRefused() async throws {
		try await upload("first", onlyIfFree: true)

		try await expectCloudProviderError(.itemAlreadyExists) { try await upload("second", onlyIfFree: true) }
		try await expectCloudProviderError(.itemAlreadyExists) { try await client.createUploadSession(named: "file.bin", in: address, condition: .free) }

		#expect(try await content() == "first")
	}

	func expectCancelledSessionLeavesNameAsItWas() async throws {
		let uploadURLOfNewFile = try await client.createUploadSession(named: "file.bin", in: address, condition: .free)
		try await uploadChunk(to: uploadURLOfNewFile)
		await client.cancelUploadSession(uploadURLOfNewFile)
		try await expectCloudProviderError(.itemNotFound) { try await client.child(named: "file.bin", in: address) }

		let identifier = try await upload("first", onlyIfFree: true)
		let uploadURLOfEdit = try await client.createUploadSession(named: "file.bin", in: address, condition: .none)
		try await uploadChunk(to: uploadURLOfEdit)
		await client.cancelUploadSession(uploadURLOfEdit)
		#expect(cancellationStatusCodes.withLock { $0 } == [204, 204])
		#expect(try await client.child(named: "file.bin", in: address).id == identifier)
		#expect(try await content() == "first")
	}

	/// An upload whose final response can't be read cancels a session that already finished.
	func expectCancellingFinishedSessionKeepsFile() async throws {
		let uploadURL = try await client.createUploadSession(named: "file.bin", in: address, condition: .free)
		let chunkURL = try makeLocalFile(in: context.tmpDirURL, content: "first")
		let driveItem = try await client.uploadChunk(to: uploadURL, fromFile: chunkURL, offset: 0, length: 5, totalLength: 5, progress: nil, onTaskCreation: nil)

		await client.cancelUploadSession(uploadURL)

		#expect(cancellationStatusCodes.withLock { $0 } == [404])
		#expect(try await client.child(named: "file.bin", in: address).id == driveItem?.id)
		#expect(try await content() == "first")
	}

	func expectConditionalSessionKeepsChangedFile() async throws {
		try await upload("", onlyIfFree: true)
		let outdatedTag = try await #require(client.uploadOccupant(named: "file.bin", in: address).emptyFileTag)
		try await upload("first", onlyIfFree: false)
		try await expectCloudProviderError(.itemAlreadyExists) { try await client.createUploadSession(named: "file.bin", in: address, condition: .unchanged(tag: outdatedTag)) }
		#expect(try await content() == "first")

		for hasSentChunk in [false, true] {
			try await upload("", onlyIfFree: false)
			let currentTag = try await #require(client.uploadOccupant(named: "file.bin", in: address).emptyFileTag)
			let uploadURL = try await client.createUploadSession(named: "file.bin", in: address, condition: .unchanged(tag: currentTag))
			if hasSentChunk {
				try await uploadChunk(to: uploadURL)
			}
			try await upload("second", onlyIfFree: false)
			do {
				try await uploadChunk(to: uploadURL, offset: hasSentChunk ? Int64(MicrosoftGraphTestFolder.chunkLength) : 0)
				Issue.record("The session accepted a chunk although another version took the name")
			} catch MicrosoftGraphError.unexpectedHTTPStatusCode(code: 404) {
				// The other version ended the session.
			}
			#expect(try await content() == "second")
		}
	}

	// MARK: - Helpers

	private func makeProvider() throws -> MicrosoftGraphCloudProvider {
		return try MicrosoftGraphCloudProvider(client: client, driveIdentifier: driveIdentifier, uploadSessionChunkLength: MicrosoftGraphTestFolder.chunkLength)
	}

	@discardableResult
	private func upload(_ content: String, onlyIfFree: Bool) async throws -> String {
		return try await client.uploadContent(named: "file.bin", in: address, fromFile: makeLocalFile(in: context.tmpDirURL, content: content), condition: onlyIfFree ? .free : .none, progress: nil, onTaskCreation: nil).id
	}

	/// Uploads a chunk that isn't the last one.
	private func uploadChunk(to uploadURL: URL, offset: Int64 = 0) async throws {
		let chunkLength = MicrosoftGraphTestFolder.chunkLength
		let chunkURL = try makeLocalFile(in: context.tmpDirURL, data: patternedData(length: chunkLength, seed: 2))
		let driveItem = try await client.uploadChunk(to: uploadURL, fromFile: chunkURL, offset: offset, length: Int64(chunkLength), totalLength: Int64(MicrosoftGraphTestFolder.fileLength), progress: nil, onTaskCreation: nil)
		#expect(driveItem == nil)
	}

	private func content() async throws -> String {
		let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		let identifier = try await client.child(named: "file.bin", in: address).id
		try await client.downloadContent(of: MicrosoftGraphAPI.ItemAddress(driveIdentifier: driveIdentifier, itemIdentifier: identifier), to: downloadURL, progress: nil, onTaskCreation: nil)
		return try String(contentsOf: downloadURL, encoding: .utf8)
	}
}
