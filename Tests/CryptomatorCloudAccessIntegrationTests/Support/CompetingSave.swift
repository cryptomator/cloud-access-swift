//
//  CompetingSave.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

/// Replaces a file once through a second provider, like another device, while a test's upload of the same file runs. The upload is held back until the file is saved.
final class CompetingSave: Sendable {
	private static let content = "Saved by another device"

	private let cloudPath: CloudPath
	private let provider: CloudProvider
	private let context: IntegrationTestContext
	private let localURL: URL
	private let preparation: @Sendable () async throws -> Void
	private let hasStarted = AtomicFlag()
	private let result = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)

	/// - Parameter preparation: Runs right before the file is saved, while the upload is already held back.
	init(at cloudPath: CloudPath, in context: IntegrationTestContext, preparation: @escaping @Sendable () async throws -> Void = {}) async throws {
		self.cloudPath = cloudPath
		self.provider = try await context.backend.kind.makeProvider()
		self.context = context
		self.localURL = try makeLocalFile(in: context.tmpDirURL, content: CompetingSave.content)
		self.preparation = preparation
	}

	/// Saves the file, unless an earlier call did.
	func run() async {
		if !hasStarted.set() {
			await save()
		}
	}

	/// Does the same as `run()` for a callback that can't suspend, such as a hook of `SplitURLSession`, and blocks its thread meanwhile.
	func runBlocking() {
		guard !hasStarted.set() else {
			return
		}
		let isSaved = DispatchSemaphore(value: 0)
		Task {
			await save()
			isSaved.signal()
		}
		_ = isSaved.wait(timeout: .now() + .seconds(Int(testWaitTimeout.components.seconds)))
	}

	/// Expects that the upload is refused although it named the version that was current when it started, and that the file saved meanwhile stays. The next lookup through the provider of the upload has to show that file, too.
	func expectToWin(over uploadingProvider: CloudProvider, upload: () async throws -> CloudItemMetadata) async throws {
		try await expectCloudProviderError(.itemAlreadyExists) {
			let uploadResult: Result<CloudItemMetadata, Error>
			do {
				uploadResult = try await .success(upload())
			} catch {
				uploadResult = .failure(error)
			}
			guard let result = result.withLock({ $0 }) else {
				throw IntegrationTestError.uploadNotInterrupted
			}
			try result.get()
			return try uploadResult.get()
		}
		_ = try await context.version(ofFileWithSize: CompetingSave.content.utf8.count, at: cloudPath, through: uploadingProvider)
		let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)
		#expect(try String(contentsOf: downloadURL, encoding: .utf8) == CompetingSave.content)
	}

	private func save() async {
		do {
			try await preparation()
			_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replace)
			result.withLock { $0 = .success(()) }
		} catch {
			result.withLock { $0 = .failure(error) }
		}
	}
}

/**
 Expects an upload in a single request to be refused if another version is saved after the upload's own lookups and before it sends the file, which only the service can notice then.

 - Returns: The path of the file, the only one in its folder.
 */
@discardableResult
func expectSingleRequestUploadToLoseRace(in context: IntegrationTestContext) async throws -> CloudPath {
	let cloudPath = try await context.makeSandbox().appendingPathComponent("file.bin")
	let version = try await context.uploadVersion("old", to: cloudPath)
	let localURL = try makeLocalFile(in: context.tmpDirURL, content: "edit")
	let competingSave = try await CompetingSave(at: cloudPath, in: context)

	try await competingSave.expectToWin(over: context.provider) {
		try await context.provider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(version), progress: nil) { _ in
			await competingSave.run()
		}
	}
	return cloudPath
}

/**
 Expects a chunked upload to replace the version that it names, and another one to be refused if another version is saved once its first chunk was sent. A service that refused every conditional commit would pass the second check alone.

 - Parameter length: The length of the uploaded files, which must be uploaded in at least two chunks.
 - Parameter makeProvider: Creates a provider that uploads files of the length in chunks, over a client with the hooks.
 */
func expectChunkedUploadToLoseRace(ofLength length: Int, in context: IntegrationTestContext, makeProvider: (SplitURLSession.Hooks) async throws -> CloudProvider) async throws {
	let cloudPath = try await context.makeSandbox().appendingPathComponent("large.bin")
	let oldVersion = try await context.uploadVersion("old", to: cloudPath)
	let localURL = try makeLocalFile(in: context.tmpDirURL, data: patternedData(length: length, seed: 3))
	let provider = try await makeProvider(SplitURLSession.Hooks())
	_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(oldVersion))
	let version = try await context.version(ofFileWithSize: length, at: cloudPath, through: provider)
	let competingSave = try await CompetingSave(at: cloudPath, in: context)
	let interruptedProvider = try await makeProvider(SplitURLSession.Hooks(willProcessCompletion: { task in
		if task is URLSessionUploadTask {
			competingSave.runBlocking()
		}
	}))

	try await competingSave.expectToWin(over: interruptedProvider) {
		try await interruptedProvider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(version))
	}
}

/**
 Expects an upload that writes a temporary file next to its target to be refused if another version is saved meanwhile, and to leave no temporary file.

 - Parameter names: Returns the names of all items in a folder, also of those that the provider leaves out.
 */
func expectUploadThroughTemporaryFileToLoseRace(through provider: CloudProvider, in context: IntegrationTestContext, names: @escaping @Sendable (CloudPath) async throws -> [String]) async throws {
	let sandbox = try await context.makeSandbox()
	let cloudPath = sandbox.appendingPathComponent("file.bin")
	let version = try await context.uploadVersion("old", to: cloudPath)
	let localURL = try makeLocalFile(in: context.tmpDirURL, data: patternedData(length: 3 * 1024 * 1024, seed: 3))
	let namesDuringUpload = OSAllocatedUnfairLock(initialState: [String]())
	let competingSave = try await CompetingSave(at: cloudPath, in: context) {
		let names = try await names(sandbox)
		namesDuringUpload.withLock { $0 = names }
	}
	let progress = Progress(totalUnitCount: 1)
	// Runs on the thread that counts the sent bytes, so the upload can't go on before the other version is saved.
	let observation = progress.observe(\.fractionCompleted) { progress, _ in
		if progress.fractionCompleted > 0 {
			competingSave.runBlocking()
		}
	}
	defer {
		observation.invalidate()
	}

	try await competingSave.expectToWin(over: provider) {
		try await provider.uploadFile(from: localURL, to: cloudPath, mode: .replaceVersion(version), progress: progress, onTaskCreation: nil)
	}
	let remainingNames = try await names(sandbox)

	#expect(namesDuringUpload.withLock { $0 }.count(where: TemporaryUploadName.matches) == 1)
	#expect(remainingNames == ["file.bin"])
}
