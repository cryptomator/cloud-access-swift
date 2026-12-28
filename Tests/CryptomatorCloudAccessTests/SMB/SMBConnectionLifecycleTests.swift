//
//  SMBConnectionLifecycleTests.swift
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
	struct SMBConnectionLifecycleTests {
		private let clock = ManualClock()

		// MARK: - Reconnecting

		@Test
		func requestAfterDropReconnectsAndNamesOldSession() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			let firstSessionID = try await connection.session().id
			await server.dropConnectionsAndWait()

			try await connection.open("a", .writing).close()

			#expect(server.connectionCount == 2)
			#expect(server.operations.filter { if case .sessionSetup = $0 { true } else { false } } == [.sessionSetup(previousSessionID: 0), .sessionSetup(previousSessionID: 0), .sessionSetup(previousSessionID: firstSessionID), .sessionSetup(previousSessionID: firstSessionID)])
		}

		/// The network goes away without notice, so the server still has the file of the old connection open.
		@Test
		func reconnectClosesFilesOfOldSession() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.open("a", .writing)
			clock.advance(by: .seconds(11))
			server.silenceConnections()
			let openPathsBeforeSignIn = OSAllocatedUnfairLock(initialState: [String]())
			server.reactOnce(to: { $0 == .negotiate }, with: { server in
				openPathsBeforeSignIn.withLock { $0 = server.openPaths }
				return .proceed
			})
			let opening = Task { try await connection.open("b", .writing) }
			await clock.waitForSleep(of: .seconds(5))

			clock.advance(by: .seconds(5))

			_ = try await cancellingValue(of: opening)
			#expect(openPathsBeforeSignIn.withLock { $0 } == ["a"])
			#expect(server.openPaths == ["b"])
		}

		@Test
		func dropFailsPendingRequestsAsSent() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .cut(applied: true) })

			let error = await #expect(throws: SMBConnectionLostError.self) { try await connection.open("a", .writing) }

			#expect(error?.wasSent == true)
			#expect(error?.isTimeLimit == false)
			#expect(server.operations.count { $0 == .createFile("a") } == 1)
		}

		@Test
		func openFileOfLostConnectionIsNotUsedAgain() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			let file = try await connection.open("a", .writing)
			await server.dropConnectionsAndWait()

			let error = await #expect(throws: SMBConnectionLostError.self) { try await file.write(Data([1]), at: 0) }

			#expect(error?.wasSent == false)
			#expect(server.connectionCount == 1)
		}

		@Test
		func failedReconnectThrowsAndLaterRequestTriesAgain() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			await server.dropConnectionsAndWait()
			server.connectError = TCPConnectionError.unreachable(underlying: POSIXError(.EHOSTUNREACH))

			await #expect(throws: SMBConnectionLostError.self) { try await connection.open("a", .writing) }
			server.connectError = nil

			try await connection.open("a", .writing).close()
		}

		// MARK: - Silence

		@Test
		func silentConnectionIsCheckedBeforeNextRequest() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			server.forgetRequests()

			clock.advance(by: .seconds(10))
			try await connection.open("a", .writing).close()
			clock.advance(by: .seconds(11))
			try await connection.open("b", .writing).close()

			#expect(server.operations == [.createFile("a"), .close("a"), .echo, .createFile("b"), .close("b")])
		}

		@Test
		func deadConnectionIsReplacedBeforeRequestIsSent() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			clock.advance(by: .seconds(11))
			server.react = { request, _ in request.connection == 0 ? .ignore(applied: true) : .proceed }
			let openings = (0 ..< 3).map { index in Task { try await connection.open("\(index)", .writing) } }
			await clock.waitForSleep(of: .seconds(5))

			clock.advance(by: .seconds(5))

			for opening in openings {
				try await cancellingValue(of: opening).close()
			}
			#expect(server.connectionCount == 2)
			#expect(server.requests.filter { $0.connection == 0 }.map(\.operation).suffix(1) == [.echo])
			#expect(server.operations.count { $0 == .echo } == 1)
		}

		@Test
		func callerCancelledDuringCheckSendsNothing() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			let session = try await connection.session()
			clock.advance(by: .seconds(11))
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .echo }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { _ = try await session.open("a", .writing) }) }

			#expect(server.operations.last == .echo)
			#expect(server.paths.isEmpty)
		}

		/// The connection ends during the request in which the caller is cancelled.
		@Test
		func cancelledCallerSignsInNoMore() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in
				canceller.cancel()
				return .cut(applied: false)
			})
			let opening = canceller.start {
				_ = try? await connection.open("a", .writing)
				_ = try await connection.open("b", .writing)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: opening) }

			#expect(server.connectionCount == 1)
		}

		@Test
		func fileOfSilentConnectionIsCheckedToo() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			let file = try await connection.open("a", .writing)
			clock.advance(by: .seconds(11))
			server.silenceConnections()
			let writing = Task { try await file.write(Data([1]), at: 0) }
			await clock.waitForSleep(of: .seconds(5))

			clock.advance(by: .seconds(5))

			let error = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: writing) }
			#expect(error?.wasSent == false)
		}

		// MARK: - Time Limits

		@Test
		func connectionWithoutAnyReplyEndsAfterSixtySeconds() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			server.react = { _, _ in .ignore(applied: false) }
			let opening = Task { try await connection.open("a", .writing) }
			await waitUntil("the request") { server.operations.contains(.createFile("a")) }

			clock.advance(by: .seconds(60))

			let error = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: opening) }
			#expect(error?.isTimeLimit == true)
			#expect(server.connectionCount == 1)
		}

		/// Replies to other requests keep the connection alive, so only the limit for a single request ends it.
		@Test
		func requestWithoutReplyEndsAfterFiveMinutesDespiteOtherReplies() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(clock: clock)
			_ = try await connection.session()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .ignore(applied: false) })
			let opening = Task { try await connection.open("a", .writing) }
			await waitUntil("the first request") { server.operations.contains(.createFile("a")) }

			for index in 0 ..< 9 {
				await waitUntil("the watchdog") { !clock.pendingSleeps.isEmpty }
				clock.advance(by: .seconds(30))
				try await connection.open("\(index)", .writing).close()
			}
			#expect(server.openConnectionCount == 1)
			await waitUntil("the watchdog") { !clock.pendingSleeps.isEmpty }
			clock.advance(by: .seconds(30))

			let error = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: opening) }
			#expect(error?.isTimeLimit == true)
		}

		// MARK: - Release

		@Test(arguments: [false, true])
		func releaseClosesConnection(afterReconnect: Bool) async throws {
			let server = SMBServerFake()
			var connection: SMBConnection? = server.makeConnection(clock: clock)
			try await connection?.open("a", .writing).close()
			if afterReconnect {
				await server.dropConnectionsAndWait()
				try await connection?.open("b", .writing).close()
			}
			#expect(server.openConnectionCount == 1)

			connection = nil

			await waitUntil("the end of the connection") { server.openConnectionCount == 0 }
		}
	}
}
