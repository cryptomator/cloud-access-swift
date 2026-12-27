//
//  DeletedUploadFolder.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

/**
 Expects an upload in a single request to throw `parentFolderDoesNotExist` if another device deletes the folder after the upload's own lookups and before it sends the file, and to leave nothing at the folder's path.

 - Parameter replacesFile: Whether the upload replaces a file with `.replace` instead of creating one.
 */
func expectSingleRequestUploadToNoticeDeletedFolder(replacesFile: Bool, in context: IntegrationTestContext) async throws {
	let folder = try await context.makeSandbox()
	let cloudPath = folder.appendingPathComponent("file.bin")
	if replacesFile {
		try await context.uploadPrerequisite("old", to: cloudPath)
	}
	let localURL = try makeLocalFile(in: context.tmpDirURL, content: "new content")
	let deletion = try await CompetingChange(in: context) { try await $0.deleteFolder(at: folder) }

	try await expectUploadToNoticeDeletedFolder(folder, deletion: deletion, in: context) {
		try await context.provider.uploadFile(from: localURL, to: cloudPath, mode: replacesFile ? .replace : .createOnly, progress: nil) { _ in
			await deletion.run()
		}
	}
}

/**
 Expects an upload of a new file in chunks to throw `parentFolderDoesNotExist` if another device deletes the folder between the first chunk and the commit, and to leave nothing at the folder's path. One small chunk is enough, because only the commit stores the file.

 - Parameter makeProvider: Creates a provider that uploads a file of any length in chunks, over a client with the hooks.
 */
func expectChunkedUploadToNoticeDeletedFolder(in context: IntegrationTestContext, makeProvider: (SplitURLSession.Hooks) async throws -> CloudProvider) async throws {
	let folder = try await context.makeSandbox()
	let localURL = try makeLocalFile(in: context.tmpDirURL, content: "new content")
	let deletion = try await CompetingChange(in: context) { try await $0.deleteFolder(at: folder) }
	let provider = try await makeProvider(SplitURLSession.Hooks(willProcessCompletion: { task in
		if task is URLSessionUploadTask {
			deletion.runBlocking()
		}
	}))

	try await expectUploadToNoticeDeletedFolder(folder, deletion: deletion, in: context) {
		try await provider.uploadFile(from: localURL, to: folder.appendingPathComponent("large.bin"), mode: .createOnly)
	}
}

private func expectUploadToNoticeDeletedFolder(_ folder: CloudPath, deletion: CompetingChange, in context: IntegrationTestContext, upload: () async throws -> CloudItemMetadata) async throws {
	try await expectCloudProviderError(.parentFolderDoesNotExist) { try await deletion.result(ofInterrupted: upload) }
	let isGone = try await eventually(on: context.backend.kind) { try await !deletion.provider.checkForItemExistence(at: folder) }

	#expect(isGone, "The upload left something at the path of the deleted folder")
}
