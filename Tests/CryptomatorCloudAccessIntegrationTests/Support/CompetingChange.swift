//
//  CompetingChange.swift
//  CryptomatorCloudAccessIntegrationTests
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
@testable import CryptomatorCloudAccessCore

/// Changes something once through a second provider, like another device, while a test's upload runs. The upload is held back until the change is done.
final class CompetingChange: Sendable {
	/// The provider of the change, which shares no cache with the provider of the upload.
	let provider: CloudProvider
	private let change: @Sendable (CloudProvider) async throws -> Void
	private let hasStarted = AtomicFlag()
	private let result = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)

	init(in context: IntegrationTestContext, change: @escaping @Sendable (_ provider: CloudProvider) async throws -> Void) async throws {
		self.provider = try await context.backend.kind.makeProvider()
		self.change = change
	}

	/// Makes the change, unless an earlier call did.
	func run() async {
		if !hasStarted.set() {
			await makeChange()
		}
	}

	/// Does the same as `run()` for a callback that can't suspend, such as a hook of `SplitURLSession`, and blocks its thread meanwhile.
	func runBlocking() {
		guard !hasStarted.set() else {
			return
		}
		let isDone = DispatchSemaphore(value: 0)
		Task {
			await makeChange()
			isDone.signal()
		}
		_ = isDone.wait(timeout: .now() + .seconds(Int(testWaitTimeout.components.seconds)))
	}

	/// Runs the upload and returns its result. An upload that wasn't interrupted, or a change that failed, throws that error instead of the upload's.
	func result(ofInterrupted upload: () async throws -> CloudItemMetadata) async throws -> CloudItemMetadata {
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

	private func makeChange() async {
		do {
			try await change(provider)
			result.withLock { $0 = .success(()) }
		} catch {
			result.withLock { $0 = .failure(error) }
		}
	}
}
