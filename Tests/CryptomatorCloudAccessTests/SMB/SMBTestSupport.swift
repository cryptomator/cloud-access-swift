//
//  SMBTestSupport.swift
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

/// A clock that stands still until the test advances it.
final class ManualClock: Sendable {
	private struct Sleeper {
		let id: UUID
		let duration: Duration
		let deadline: ContinuousClock.Instant
		let continuation: CheckedContinuation<Void, any Error>
	}

	private struct State {
		var now = ContinuousClock.now
		var sleepers = [Sleeper]()
	}

	private let state = OSAllocatedUnfairLock(initialState: State())

	var timing: SMBTiming {
		return SMBTiming(now: { self.state.withLock { $0.now } }, sleep: sleep)
	}

	/// The durations of the sleeps that haven't ended.
	var pendingSleeps: [Duration] {
		return state.withLock { $0.sleepers.map(\.duration) }
	}

	@Sendable
	func sleep(for duration: Duration) async throws {
		let id = UUID()
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
				let isCancelled = state.withLock { state in
					guard !Task.isCancelled else {
						return true
					}
					state.sleepers.append(Sleeper(id: id, duration: duration, deadline: state.now + duration, continuation: continuation))
					return false
				}
				if isCancelled {
					continuation.resume(throwing: CancellationError())
				}
			}
		} onCancel: {
			let sleeper = state.withLock { state in
				state.sleepers.firstIndex { $0.id == id }.map { state.sleepers.remove(at: $0) }
			}
			sleeper?.continuation.resume(throwing: CancellationError())
		}
	}

	func advance(by duration: Duration) {
		let sleepers = state.withLock { state in
			state.now += duration
			let now = state.now
			defer { state.sleepers.removeAll { $0.deadline <= now } }
			return state.sleepers.filter { $0.deadline <= now }
		}
		for sleeper in sleepers {
			sleeper.continuation.resume()
		}
	}

	/// Waits until someone sleeps for the duration.
	func waitForSleep(of duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
		await waitUntil("a sleep of \(duration)", sourceLocation: sourceLocation) { self.pendingSleeps.contains(duration) }
	}
}

/// Waits for a state that the code under test doesn't signal, and fails the test if it doesn't come.
func waitUntil(_ description: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
	let deadline = ContinuousClock.now + testWaitTimeout
	while !condition() {
		guard ContinuousClock.now < deadline else {
			Issue.record("Waited in vain for \(description)", sourceLocation: sourceLocation)
			return
		}
		try? await Task.sleep(for: .milliseconds(1))
	}
}

extension SMBServerFake {
	var account: SMBAccount {
		return SMBAccount(host: "fake", port: 445, username: configuration.username, password: configuration.password, domain: nil)
	}

	func makeConnection(share: String = "share", offer: SMBNegotiationOffer = SMBNegotiationOffer(), clock: ManualClock = ManualClock()) -> SMBConnection {
		return SMBConnection(SMBShareAddress(account: account, name: share), offer: offer, timing: clock.timing) { self.makeTransport() }
	}

	/// Ends every connection and waits until the client has noticed.
	func dropConnectionsAndWait() async {
		dropConnections()
		await waitUntil("the client's reaction to the drop") { self.closedTransportCount == self.connectionCount }
	}

	/// Reacts to the first request that `isMatch` accepts, and to every other one as before.
	func reactOnce(to isMatch: @escaping @Sendable (SMBRequestRecord.Operation) -> Bool, with reaction: @escaping @Sendable (SMBServerFake) -> SMBRequestReaction) {
		let isDone = OSAllocatedUnfairLock(initialState: false)
		let previous = react
		react = { request, server in
			let isFirst = isDone.withLock { isDone in
				guard !isDone, isMatch(request.operation) else {
					return false
				}
				isDone = true
				return true
			}
			return isFirst ? reaction(server) : previous(request, server)
		}
	}

	/// Ends the connection at the first request that `isMatch` accepts, and runs `change` before the client can sign in again, as another client could.
	func dropOnce(at isMatch: @escaping @Sendable (SMBRequestRecord.Operation) -> Bool, isApplied: Bool, beforeReconnect change: @escaping @Sendable (SMBServerFake) -> Void) {
		reactOnce(to: isMatch, with: { server in
			server.reactOnce(to: { $0 == .negotiate }, with: { server in
				change(server)
				return .proceed
			})
			return .cut(applied: isApplied)
		})
	}
}

extension SMBOpenOptions {
	static let reading = SMBOpenOptions(access: [.readData, .readAttributes, .synchronize])
	static let writing = SMBOpenOptions(access: [.writeData, .readAttributes, .delete, .synchronize], disposition: .create, createOptions: .nonDirectory)
}
