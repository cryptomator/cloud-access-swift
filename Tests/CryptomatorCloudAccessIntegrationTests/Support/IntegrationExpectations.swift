//
//  IntegrationExpectations.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 15.10.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import CryptomatorCloudAccessTestSupport
import Foundation
import Testing

/// `expectError(_:sourceLocation:_:)` for a `CloudProviderError`, which a test can then write without its type, e.g., `.unauthorized`.
func expectCloudProviderError(_ expected: CloudProviderError, sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> some Any) async throws {
	try await expectError(expected, sourceLocation: sourceLocation, operation)
}

/**
 Expects the operation to throw the given error.

 A transient error is rethrown instead of recorded, so that the test runner retries the test.
 */
func expectError<ExpectedError: Error & Equatable>(_ expected: ExpectedError, sourceLocation: SourceLocation = #_sourceLocation, _ operation: () async throws -> some Any) async throws {
	do {
		_ = try await operation()
		Issue.record("Expected \(expected), but nothing was thrown", sourceLocation: sourceLocation)
	} catch {
		if isTransientIntegrationError(error) {
			throw error
		}
		#expect((error as? ExpectedError) == expected, "Expected \(expected), but \(error) was thrown", sourceLocation: sourceLocation)
	}
}

/**
 Checks the condition until it holds, to wait out the visibility lag of a remote provider. The local file system is checked once.

 Other providers are polled with exponential backoff. An eventually consistent provider gets up to 60 seconds, after which `IntegrationTestError.consistencyTimeout` is thrown, because there the lag is the expected flake. Any other provider gets up to 20 seconds, after which the result is `false`, so that a regression fails the test instead of being retried.
 */
func eventually(on kind: IntegrationProvider, _ condition: () async throws -> Bool) async throws -> Bool {
	guard kind.isRemote else {
		return try await condition()
	}
	let budget: Duration = kind.isEventuallyConsistent ? .seconds(60) : .seconds(20)
	let clock = ContinuousClock()
	let deadline = clock.now + budget
	var delay: Duration = .milliseconds(500)
	while true {
		if try await condition() {
			return true
		}
		guard clock.now < deadline else {
			if kind.isEventuallyConsistent {
				throw IntegrationTestError.consistencyTimeout
			}
			return false
		}
		try await Task.sleep(for: min(delay, deadline - clock.now))
		delay = min(delay * 2, .seconds(8))
	}
}

/// Waits until the item that was just created is visible through the given provider, so that the next step doesn't fail on the visibility lag.
func waitUntilVisible(_ cloudPath: CloudPath, through provider: CloudProvider, on kind: IntegrationProvider) async throws {
	guard try await eventually(on: kind, { try await provider.checkForItemExistence(at: cloudPath) }) else {
		throw IntegrationTestError.itemNotVisible(cloudPath)
	}
}

/// Returns data whose 4-byte words are their offset XORed with the seed, so that its parts differ, and so does data of another seed.
func patternedData(length: Int, seed: UInt32) -> Data {
	let words = stride(from: 0, to: length, by: 4).map { (UInt32($0) ^ seed).littleEndian }
	return words.withUnsafeBufferPointer { Data(buffer: $0) }
}

/**
 Uploads patterned data as a new file and then replacing it with data of the length, and expects each download to equal its upload.

 - Parameter initialLength: The length of the new file, if it differs from that of the file replacing it, e.g., so that an empty file replaces one with content.
 */
func expectUploadRoundTrips(ofLength length: Int, initialLength: Int? = nil, to cloudPath: CloudPath, through provider: CloudProvider, in context: IntegrationTestContext) async throws {
	for (replaceExisting, seed) in [(false, UInt32(1)), (true, UInt32(2))] {
		let data = patternedData(length: replaceExisting ? length : initialLength ?? length, seed: seed)
		let localURL = try makeLocalFile(in: context.tmpDirURL, data: data)

		let metadata = try await provider.uploadFile(from: localURL, to: cloudPath, replaceExisting: replaceExisting)
		let downloadURL = context.tmpDirURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		_ = try await provider.downloadFile(from: cloudPath, to: downloadURL)

		#expect(metadata.size == data.count)
		#expect(try Data(contentsOf: downloadURL) == data, "The download differs from the upload")
	}
}

// MARK: - Listed Items

/// What a listing says about an item apart from its date and size, which differ between providers.
struct ListedItem: Equatable {
	let name: String
	let cloudPath: CloudPath
	let itemType: CloudItemType
}

extension Sequence<CloudItemMetadata> {
	/// The items sorted by name.
	func listedItems() -> [ListedItem] {
		return map { ListedItem(name: $0.name, cloudPath: $0.cloudPath, itemType: $0.itemType) }.sorted { $0.name < $1.name }
	}
}
