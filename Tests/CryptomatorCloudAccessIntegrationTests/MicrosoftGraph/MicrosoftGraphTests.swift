//
//  MicrosoftGraphTests.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 16.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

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

		/// Uploads an empty file as a new file, and one that replaces a file of 1 KiB, which a round trip of an empty file alone wouldn't show.
		static func expectEmptyFileUploads(through provider: CloudProvider, in context: IntegrationTestContext) async throws {
			let sandbox = try await context.makeSandbox()
			try await expectUploadRoundTrips(ofLength: 0, to: sandbox.appendingPathComponent("new.bin"), through: provider, in: context)
			try await expectUploadRoundTrips(ofLength: 0, initialLength: 1024, to: sandbox.appendingPathComponent("replaced.bin"), through: provider, in: context)
		}
	}
}
