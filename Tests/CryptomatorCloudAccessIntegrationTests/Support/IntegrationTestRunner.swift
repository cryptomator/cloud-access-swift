//
//  IntegrationTestRunner.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 15.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import CryptomatorCloudAccessTestSupport
import Foundation
import Testing

/// What a test of a backend works with. Each attempt of a test gets a new context.
struct IntegrationTestContext: Sendable {
	let backend: IntegrationBackend
	let provider: CloudProvider
	let treeRoot: CloudPath
	let tmpDirURL: URL
	private let fixture: IntegrationFixture

	init(fixture: IntegrationFixture) throws {
		self.backend = fixture.backend
		self.provider = try fixture.makeProvider()
		self.treeRoot = fixture.treeRoot
		self.tmpDirURL = try makeTemporaryDirectory()
		self.fixture = fixture
	}

	/// Creates an empty folder that only this attempt uses.
	func makeSandbox() async throws -> CloudPath {
		let cloudPath = sandboxPath()
		try await createPrerequisiteFolder(at: cloudPath)
		return cloudPath
	}

	/// Returns a unique path in an existing folder, without creating anything there.
	func sandboxPath() -> CloudPath {
		return fixture.sandboxesPath.appendingPathComponent(UUID().uuidString)
	}

	/// Creates a folder that the operation under test needs, and waits until it is visible. A create isn't retried, because the vault decorator's `createFolder` isn't idempotent.
	func createPrerequisiteFolder(at cloudPath: CloudPath) async throws {
		try await provider.createFolder(at: cloudPath)
		try await waitUntilVisible(cloudPath, through: provider, on: backend.kind)
	}

	/// Uploads a file that the operation under test needs, and waits until it is visible.
	func uploadPrerequisite(_ content: String, to cloudPath: CloudPath) async throws {
		let localURL = try makeLocalFile(in: tmpDirURL, content: content)
		_ = try await provider.uploadFile(from: localURL, to: cloudPath, mode: .createOnly)
		try await waitUntilVisible(cloudPath, through: provider, on: backend.kind)
		try await waitUntilListed(cloudPath, size: content.utf8.count)
	}

	/// Uploads a file that the operation under test needs, waits until it is visible, and returns its version. The content must differ in length from the file's content before.
	func uploadVersion(_ content: String, to cloudPath: CloudPath, mode: CloudUploadMode = .createOnly) async throws -> CloudItemVersion {
		_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: content), to: cloudPath, mode: mode)
		let version = try await version(ofFileWithSize: content.utf8.count, at: cloudPath, through: provider)
		try await waitUntilListed(cloudPath, size: content.utf8.count)
		return version
	}

	/// Waits until a listing shows the file with the size, if the provider's listings can lag behind its lookups. On pCloud, a provider that has cached the file's ID finds the file before a listing shows it. Any provider that hasn't, e.g., that of another device, finds it only through a listing.
	private func waitUntilListed(_ cloudPath: CloudPath, size: Int) async throws {
		guard backend.kind.isEventuallyConsistent else {
			return
		}
		_ = try await eventually(on: backend.kind) {
			try await provider.fetchItemListExhaustively(forFolderAt: cloudPath.deletingLastPathComponent()).items.contains { $0.cloudPath == cloudPath && $0.size == size }
		}
	}

	/// Waits until the provider's lookup shows a file of the size, so that a lagging one doesn't return the version before, and returns its version.
	func version(ofFileWithSize size: Int, at cloudPath: CloudPath, through provider: CloudProvider) async throws -> CloudItemVersion {
		var version: CloudItemVersion?
		let isVisible = try await eventually(on: backend.kind) {
			do {
				let metadata = try await provider.fetchItemMetadata(at: cloudPath)
				version = metadata.version
				return metadata.size == size
			} catch CloudProviderError.itemNotFound {
				return false
			}
		}
		guard isVisible else {
			throw IntegrationTestError.itemNotVisible(cloudPath)
		}
		return try #require(version, "The file has no version")
	}

	/// The account's provider below any vault, and the vault's path in it, or `nil` for a plain backend.
	var rawProviderAndVaultPath: (provider: CloudProvider, vaultPath: CloudPath?) {
		return (fixture.account.provider, fixture.vault?.path)
	}

	/// A new provider of the backend, which starts with cold caches.
	func makeProvider() throws -> CloudProvider {
		return try fixture.makeProvider()
	}

	/// A new provider of the backend that shares no cache with `provider`, also not the item IDs of the account's provider, like another device.
	func makeProviderOfOtherDevice() async throws -> CloudProvider {
		return try await fixture.makeProvider(over: backend.kind.makeProvider())
	}

	/// `makeProviderOfOtherDevice()` with a recorder of the calls that reach its own raw provider, which is how a test sees the ciphertext paths of a vault.
	func makeRecordingProviderOfOtherDevice() async throws -> (provider: CloudProvider, recorder: PathRecordingProvider) {
		let recorder = try await PathRecordingProvider(delegate: backend.kind.makeProvider())
		return try (fixture.makeProvider(over: recorder), recorder)
	}

	/// A provider that lists at most 3 items per page.
	func makeLimitedProvider() throws -> CloudProvider {
		return try fixture.makeLimitedProvider()
	}

	/// A new provider of the backend and a recorder of its calls to the account's provider, which is how a test sees the ciphertext paths of a vault. A vault backend's provider starts with a cold name cache.
	func makeRecordingProvider() throws -> (provider: CloudProvider, recorder: PathRecordingProvider) {
		return try fixture.makeRecordingProvider()
	}

	/// The provider of the account, which `provider` and the recording providers of a vault backend pass ciphertext paths to.
	var rawProvider: CloudProvider {
		return fixture.account.provider
	}

	/// A provider of the vault of a vault backend, opened from the vault's files with its password.
	func openVault() async throws -> CloudProvider {
		let vault = try #require(fixture.vault, "\(backend.token) has no vault")
		return try await vault.open(delegate: fixture.account.provider)
	}

	/// A provider with an invalid credential of its own.
	func makeUnauthorizedProvider() async throws -> CloudProvider {
		return try await IntegrationFixtures.shared.unauthorizedProvider(for: backend.kind)
	}
}

private let attemptBudget: Duration = .seconds(300)
private let retryBackoffs: [Duration] = [.seconds(2), .seconds(8)]

/**
 Runs the body of a test with the fixture of the backend.

 An attempt that fails with a transient error, see `isTransientIntegrationError(_:)`, is retried in a new context, at most twice. Any other error fails the test without a retry.

 The body runs while it holds one of the provider's permits, so that the account isn't overloaded. It gets at most 5 minutes from the moment it got the permit. An attempt that takes longer fails with `IntegrationTestError.budgetExceeded` and is left running, because a running request doesn't respond to cancellation.
 */
func withIntegrationFixture(_ backend: IntegrationBackend, _ body: @escaping @Sendable (IntegrationTestContext) async throws -> Void) async throws {
	try await withIntegrationFixture(backend, budget: attemptBudget, backoffs: retryBackoffs, semaphore: backend.kind.semaphore, body)
}

func withIntegrationFixture(_ backend: IntegrationBackend, budget: Duration, backoffs: [Duration], semaphore: AsyncSemaphore, _ body: @escaping @Sendable (IntegrationTestContext) async throws -> Void) async throws {
	try await retryingTransientErrors(of: backend.token, backoffs: backoffs) {
		// The fixture is awaited without a permit, because its build takes permits of the same semaphore.
		let fixture = try await IntegrationFixtures.shared.fixture(for: backend)
		// The context is created with the permit, so that only tests that run hold a provider and a temporary folder.
		try await semaphore.withPermit(budget: budget) {
			let context = try IntegrationTestContext(fixture: fixture)
			defer {
				removeItemRecordingFailure(at: context.tmpDirURL)
			}
			try await body(context)
		}
	}
}

/// Runs the body of a test that needs no fixture with the retries, the permit and the budget of `withIntegrationFixture(_:_:)`.
func withIntegrationRetries(on kind: IntegrationProvider, _ body: @escaping @Sendable () async throws -> Void) async throws {
	try await retryingTransientErrors(of: kind.rawValue, backoffs: retryBackoffs) {
		try await kind.semaphore.withPermit(budget: attemptBudget, body)
	}
}

private func retryingTransientErrors(of token: String, backoffs: [Duration], _ attempt: () async throws -> Void) async throws {
	for attemptNumber in 1 ... backoffs.count + 1 {
		do {
			try await attempt()
			return
		} catch {
			guard attemptNumber <= backoffs.count, isTransientIntegrationError(error) else {
				throw error
			}
			print("[integration-retry] \(Test.current?.name ?? "-") \(token) attempt \(attemptNumber): \(error)")
			try await Task.sleep(for: backoffs[attemptNumber - 1])
		}
	}
}
