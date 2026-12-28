//
//  SSHClockFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessSFTP

/// A clock that stands still until the test advances it.
final class SSHClockFake: Sendable {
	private struct Sleeper {
		let id: UUID
		let deadline: ContinuousClock.Instant
		let continuation: CheckedContinuation<Void, any Error>
	}

	private struct State {
		var now = ContinuousClock.now
		var sleepers = [Sleeper]()
		var cancelledIDs = Set<UUID>()
	}

	private let state = OSAllocatedUnfairLock(initialState: State())

	var timing: SSHTiming {
		return SSHTiming(now: { self.state.withLock { $0.now } }, sleepUntil: { try await self.sleep(until: $0) })
	}

	private func sleep(until deadline: ContinuousClock.Instant) async throws {
		let id = UUID()
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				let result = state.withLock { state -> Result<Void, any Error>? in
					guard !state.cancelledIDs.contains(id) else {
						return .failure(CancellationError())
					}
					guard deadline > state.now else {
						return .success(())
					}
					state.sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
					return nil
				}
				if let result {
					continuation.resume(with: result)
				}
			}
		} onCancel: {
			let sleeper = state.withLock { state in
				state.cancelledIDs.insert(id)
				return state.sleepers.firstIndex { $0.id == id }.map { state.sleepers.remove(at: $0) }
			}
			sleeper?.continuation.resume(throwing: CancellationError())
		}
	}

	/// Returns once somebody sleeps until the duration from now has passed.
	func waitForSleeper(lasting duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
		let deadline = ContinuousClock.now + testWaitTimeout
		while !state.withLock({ state in state.sleepers.contains { $0.deadline == state.now + duration } }) {
			guard deadline > .now else {
				Issue.record("Nobody sleeps for \(duration)", sourceLocation: sourceLocation)
				return
			}
			try? await Task.sleep(for: .milliseconds(1))
		}
	}

	func advance(by duration: Duration) {
		let sleepers = state.withLock { state in
			state.now += duration
			defer {
				state.sleepers.removeAll { $0.deadline <= state.now }
			}
			return state.sleepers.filter { $0.deadline <= state.now }
		}
		for sleeper in sleepers {
			sleeper.continuation.resume()
		}
	}
}
