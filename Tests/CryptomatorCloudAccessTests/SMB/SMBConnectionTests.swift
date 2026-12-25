//
//  SMBConnectionTests.swift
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
	struct SMBConnectionTests {
		private let clock = ManualClock()

		// MARK: - Sign-In

		@Test(arguments: SMBServerProfile.allCases, SMBDialect.allCases)
		func everyDialectSignsAllRequests(profile: SMBServerProfile, dialect: SMBDialect) async throws {
			let server = SMBServerFake(profile)
			guard server.configuration.dialects.contains(dialect) else {
				return
			}
			let connection = server.makeConnection(offer: SMBNegotiationOffer(dialects: [dialect]))

			try await expectFileRoundTrip(on: connection, server: server)

			let setUpCount = 3
			#expect(server.requests.dropFirst(setUpCount).allSatisfy { $0.isSigned && !$0.isEncrypted })
			#expect(server.operations.contains(.validateNegotiation) == (dialect != .smb311))
		}

		@Test(arguments: [
			SMBNegotiationOffer(dialects: [.smb300], ciphers: [.aes128GCM, .aes128CCM]),
			SMBNegotiationOffer(dialects: [.smb302], ciphers: [.aes128CCM]),
			SMBNegotiationOffer(dialects: [.smb311], ciphers: [.aes128GCM]),
			SMBNegotiationOffer(dialects: [.smb311], ciphers: [.aes128CCM])
		])
		func encryptedShareEncryptsAllRequests(offer: SMBNegotiationOffer) async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection(share: "sealed", offer: offer)

			try await expectFileRoundTrip(on: connection, server: server)

			#expect(!server.requests.dropFirst(4).contains { !$0.isEncrypted })
			#expect(!server.requests.filter { $0.operation == .validateNegotiation }.contains { !$0.isSigned })
		}

		@Test
		func encryptedSessionEncryptsFromTreeConnectOn() async throws {
			var configuration = SMBServerConfiguration()
			configuration.encryptsSessions = true
			let server = SMBServerFake(configuration)

			try await expectFileRoundTrip(on: server.makeConnection(), server: server)

			#expect(!server.requests.dropFirst(3).contains { !$0.isEncrypted })
		}

		@Test(arguments: [[SMBDialect.smb210], [.smb311]])
		func encryptedShareWithoutCommonCipherIsRefused(dialects: [SMBDialect]) async {
			var configuration = SMBServerConfiguration()
			configuration.ciphers = [.aes128CCM]
			let connection = SMBServerFake(configuration).makeConnection(share: "sealed", offer: SMBNegotiationOffer(dialects: dialects, ciphers: [.aes128GCM]))

			await #expect(throws: SMBError.encryptionUnavailable) { try await connection.session() }
		}

		@Test
		func rejectedLoginThrowsUnauthorizedAlthoughUnsigned() async {
			let server = SMBServerFake()
			let account = SMBAccount(host: "fake", port: 445, username: "user", password: "wrong", domain: nil)
			let connection = SMBConnection(SMBShareAddress(account: account, name: "share"), timing: clock.timing) { server.makeTransport() }

			await #expect(throws: CloudProviderError.unauthorized) { try await connection.session() }
			await waitUntil("the end of the connection") { server.openConnectionCount == 0 }
		}

		@Test(arguments: [SMBStatus.logonFailure, .wrongPassword, .noSuchUser, .accountRestriction, .invalidLogonHours, .passwordExpired, .passwordMustChange, .accountDisabled, .accountExpired, .accountLockedOut, .logonTypeNotGranted])
		func loginThatOnlyTheUserCanSolveThrowsUnauthorized(status: SMBStatus) async {
			let server = SMBServerFake()
			server.react = { request, _ in
				if case .sessionSetup = request.operation { .fail(status) } else { .proceed }
			}

			await #expect(throws: CloudProviderError.unauthorized) { try await server.makeConnection().session() }
		}

		@Test
		func guestSessionIsRefused() async {
			var configuration = SMBServerConfiguration()
			configuration.admitsOnlyGuests = true
			let server = SMBServerFake(configuration)

			await #expect(throws: SMBError.guestSession) { try await server.makeConnection().session() }
			#expect(!server.operations.contains { if case .treeConnect = $0 { true } else { false } })
		}

		@Test
		func signInHasTwentySeconds() async {
			let server = SMBServerFake()
			server.react = { request, _ in
				if case .treeConnect = request.operation { .ignore(applied: false) } else { .proceed }
			}
			let connection = server.makeConnection(clock: clock)
			let opening = Task { try await connection.session() }
			await waitUntil("the request for the share") { server.requests.count == 4 }

			clock.advance(by: .seconds(20))

			let error = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: opening) }
			#expect(error?.isTimeLimit == true)
		}

		@Test
		func concurrentCallersShareOneConnection() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()

			try await withThrowingTaskGroup(of: Void.self) { group in
				for _ in 0 ..< 10 {
					group.addTask { _ = try await connection.session() }
				}
				try await group.waitForAll()
			}

			#expect(server.connectionCount == 1)
		}

		// MARK: - Protection

		@Test(arguments: [TamperCase.unsignedReply, .changedReply])
		func unprotectedReplyEndsConnection(testCase: TamperCase) async throws {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("a") }
			let connection = server.makeConnection(offer: SMBNegotiationOffer(dialects: [.smb311]))
			_ = try await connection.session()
			server.tamper = { _, reply in testCase.apply(to: reply) }

			await #expect(throws: SMBError.signatureMismatch) { try await connection.open("a", .reading) }

			#expect(server.openConnectionCount == 0)
			server.tamper = { $1 }
			try await connection.open("a", .reading).close()
		}

		@Test
		func signedReplyToEncryptedRequestEndsConnection() async throws {
			var configuration = SMBServerConfiguration()
			configuration.encryptsReplies = false
			let server = SMBServerFake(configuration)
			server.withTree { _ = $0.addFile("a") }
			let connection = server.makeConnection(share: "sealed")
			_ = try await connection.session()

			await #expect(throws: SMBError.signatureMismatch) { try await connection.open("a", .reading) }

			#expect(server.openConnectionCount == 0)
		}

		@Test(arguments: SMBDialect.allCases)
		func unsignedEndOfSignInIsRefused(dialect: SMBDialect) async {
			let server = SMBServerFake()
			let count = OSAllocatedUnfairLock(initialState: 0)
			server.tamper = { request, reply in
				guard case .sessionSetup = request.operation, count.withLock({ $0 += 1; return $0 }) == 2 else {
					return reply
				}
				return TamperCase.unsignedReply.apply(to: reply)
			}

			await #expect(throws: SMBError.signatureMismatch) { try await server.makeConnection(offer: SMBNegotiationOffer(dialects: [dialect])).session() }
		}

		@Test
		func unsolicitedMessageIsIgnored() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			_ = try await connection.session()

			var header = SMBHeader(command: 18, credits: 0, messageID: .max)
			header.flags = .serverToClient
			server.sendUnsolicited(makeData { header.encode(to: &$0) } + Data(count: 24))

			try await expectFileRoundTrip(on: connection, server: server)
			#expect(server.connectionCount == 1)
		}

		/// Someone on the way can send the client's request back, whose signature is valid. Its status field reads as a success.
		@Test
		func ownRequestIsNotTakenForItsReply() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			let file = try await connection.open("a", .writing)
			let lastRequest = OSAllocatedUnfairLock(initialState: Data())
			server.tamperRequest = { frame in
				lastRequest.withLock { $0 = frame }
				return frame
			}
			server.tamper = { _, _ in lastRequest.withLock { $0 } }

			await #expect(throws: SMBError.unexpectedResponse) { try await file.rename(to: "b", replaceExisting: false) }

			#expect(server.openConnectionCount == 0)
		}

		/// Someone on the way can send such a message. It ends within its own header, or leaves too little for the next one.
		@Test(arguments: [UInt32(1), 8, 56, 63, 65, 68])
		func messageWithImpossibleLengthEndsConnection(nextOffset: UInt32) async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			_ = try await connection.session()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .ignore(applied: false) })
			let opening = Task { try await connection.open("a", .writing) }
			await waitUntil("the request") { server.operations.contains(.createFile("a")) }

			// Only an unsolicited message gets past the check of its signature to the next one.
			var header = SMBHeader(command: 5, credits: 0, messageID: nextOffset < SMBHeader.length ? 1000 : .max)
			header.flags = [.serverToClient, .signed]
			header.nextOffset = nextOffset
			server.sendUnsolicited(makeData { header.encode(to: &$0) } + Data(count: 64))

			await #expect(throws: SMBError.unexpectedResponse) { try await cancellingValue(of: opening) }
			#expect(server.openConnectionCount == 0)
			try await expectFileRoundTrip(on: connection, server: server)
		}

		/// Someone on the way can forge this answer, so it counts as a lost connection and not as an attack, whether or not it is signed.
		@Test(arguments: [SMBStatus.networkSessionExpired, .userSessionDeleted, .networkNameDeleted], [false, true])
		func endedSessionCountsAsLostConnection(status: SMBStatus, isSigned: Bool) async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			_ = try await connection.session()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .fail(status) })
			if !isSigned {
				server.tamper = { _, reply in TamperCase.unsignedReply.apply(to: reply) }
			}

			let error = await #expect(throws: SMBConnectionLostError.self) { try await connection.open("a", .writing) }

			#expect(error?.wasSent == true)
			server.tamper = { $1 }
			try await expectFileRoundTrip(on: connection, server: server)
			#expect(server.connectionCount == 2)
		}

		// MARK: - Downgrade Check

		@Test(arguments: [DowngradeCase.changedAnswer, .accessDenied, .unsignedReply])
		func failedDowngradeCheckIsRefused(testCase: DowngradeCase) async {
			let server = SMBServerFake(.apple)
			switch testCase {
			case .changedAnswer:
				// The capabilities are at byte 24 of the body.
				server.tamper = { request, reply in
					var reply = reply
					if request.operation == .negotiate {
						reply[SMBHeader.length + 24] ^= 0x40
					}
					return reply
				}
			case .accessDenied:
				server.react = { request, _ in request.operation == .validateNegotiation ? .fail(.accessDenied) : .proceed }
			case .unsignedReply:
				server.tamper = { request, reply in request.operation == .validateNegotiation ? TamperCase.unsignedReply.apply(to: reply) : reply }
			}

			await #expect(throws: SMBError.insecureNegotiation) { try await server.makeConnection().session() }
			#expect(server.connectionCount == 1)
		}

		@Test
		func strippedDialectListEndsConnection() async {
			let server = SMBServerFake()
			server.tamperRequest = { frame in
				guard frame[12] == SMBCommand.negotiate.rawValue else {
					return frame
				}
				// Only the first dialect, SMB 2.0.2, is left.
				var frame = frame
				frame[SMBHeader.length + 2] = 1
				return frame
			}

			await #expect(throws: SMBConnectionLostError.self) { try await server.makeConnection().session() }
			#expect(server.operations.last == .validateNegotiation)
		}

		@Test
		func signedErrorOfDowngradeCheckIsAccepted() async throws {
			let server = SMBServerFake(.apple)
			server.react = { request, _ in request.operation == .validateNegotiation ? .fail(SMBServerFake.invalidParameter) : .proceed }

			try await expectFileRoundTrip(on: server.makeConnection(), server: server)
		}

		// MARK: - Credits

		@Test
		func singleCreditTransfersSmallBlocks() async throws {
			let server = SMBServerFake()
			server.creditLimit = 1
			let connection = server.makeConnection()
			let session = try await connection.session()

			#expect(await session.maxTransferLength(for: .write) == 64 * 1024)
			try await withThrowingTaskGroup(of: Void.self) { group in
				for index in 0 ..< 5 {
					group.addTask {
						let file = try await connection.open("f\(index)", .writing)
						try await file.write(Data(count: 64 * 1024), at: 0)
						await file.close()
					}
				}
				try await group.waitForAll()
			}

			#expect(server.paths == (0 ..< 5).map { "f\($0)" })
		}

		@Test(arguments: [(SMBDialect.smb202, true, UInt16(0), 64 * 1024), (.smb210, true, 4, 256 * 1024), (.smb210, false, 0, 64 * 1024)])
		func creditChargeOfDialect(dialect: SMBDialect, supportsMultipleCredits: Bool, charge: UInt16, length: Int) async throws {
			var configuration = SMBServerConfiguration()
			configuration.supportsMultipleCredits = supportsMultipleCredits
			let server = SMBServerFake(configuration)
			let connection = server.makeConnection(offer: SMBNegotiationOffer(dialects: [dialect]))
			let file = try await connection.open("a", .writing)

			let maxLength = await file.session.maxTransferLength(for: .write)
			try await file.write(Data(count: maxLength), at: 0)
			try await file.flush()

			#expect(maxLength == length)
			let requests = server.requests.suffix(2)
			#expect(requests.first?.creditCharge == charge)
			#expect(requests.last?.messageID == (requests.first?.messageID ?? 0) + UInt64(max(1, charge)))
		}

		/// The link is open by then, so only the request that closes it may follow.
		@Test
		func callerCancelledDuringRequestSendsNoOtherButClose() async {
			let server = SMBServerFake()
			server.withTree { _ = $0.addLink("link", to: "none") }
			let connection = server.makeConnection()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .open("link") }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { _ = try await connection.open("link", .lookup) }) }

			#expect(server.operations.suffix(2) == [.open("link"), .close("link")])
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func callerCancelledWhileWaitingForCreditsSendsNothing() async throws {
			let server = SMBServerFake()
			server.creditLimit = 1
			let connection = server.makeConnection()
			_ = try await connection.session()
			let gate = Gate()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .hold(gate) })
			let first = Task { try await connection.open("a", .writing) }
			await waitUntil("the first request") { server.operations.contains(.createFile("a")) }

			let second = Task { try await connection.open("b", .writing) }
			try await Task.sleep(for: .milliseconds(20))
			second.cancel()

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: second) }
			gate.open()
			try await cancellingValue(of: first).close()
			#expect(server.paths == ["a"])
		}

		/// If the credits that the cancelled caller gives back don't suffice for the next request, the connection ends, because no outstanding reply could bring more.
		@Test(arguments: [false, true])
		func callerCancelledAfterGettingCreditsLeavesThemToNext(isNextTooLarge: Bool) async throws {
			let nextRequest: SMBRequest = try isNextTooLarge ? .read(.none, offset: 0, length: 128 * 1024) : .create(path: "next", options: .writing)
			for _ in 0 ..< 100 {
				let server = SMBServerFake()
				server.creditLimit = 1
				let connection = server.makeConnection()
				let session = try await connection.session()
				let gate = Gate()
				server.reactOnce(to: { $0 == .createFile("first") }, with: { _ in .hold(gate) })
				let canceller = TaskCanceller<Data>()
				let first = Task { try await session.performObserved(.create(path: "first", options: .writing), onReply: { canceller.cancel() }) }
				await waitUntil("the first request") { server.operations.contains(.createFile("first")) }
				let (cancelledIsWaiting, nextIsWaiting) = (TestSignal("the cancelled request"), TestSignal("the next request"))
				let cancelled = canceller.start { try await session.performObserved(.create(path: "cancelled", options: .writing), onStart: { cancelledIsWaiting.fulfill() }) }
				await cancelledIsWaiting.wait()
				let next = Task { try await session.performObserved(nextRequest, onStart: { nextIsWaiting.fulfill() }) }
				await nextIsWaiting.wait()
				gate.open()
				_ = try await cancellingValue(of: first)
				do {
					_ = try await cancellingValue(of: cancelled)
					// Now and then, the waiting request is sent before it is cancelled, and the test starts over.
					_ = try? await cancellingValue(of: next)
					continue
				} catch is CancellationError {}
				if isNextTooLarge {
					await #expect(throws: SMBError.unexpectedResponse) { try await cancellingValue(of: next) }
					#expect(server.paths == ["first"])
					#expect(server.openConnectionCount == 0)
				} else {
					_ = try await cancellingValue(of: next)
					#expect(server.paths == ["first", "next"])
					#expect(server.openConnectionCount == 1)
				}
				await connection.close()
				return
			}
			Issue.record("The cancelled request was always sent")
		}

		/// The server takes only a part and then grants fewer credits than the rest would cost at once.
		@Test
		func restOfShortWriteFitsFewerCredits() async throws {
			let server = SMBServerFake()
			server.creditLimit = 4
			let connection = server.makeConnection()
			let file = try await connection.open("a", .writing)
			let content = Data((0 ..< 256 * 1024).map { UInt8(truncatingIfNeeded: $0 / 5) })
			server.maxWrittenCount = 100_000
			server.reactOnce(to: { $0 == .write("a", count: content.count) }, with: { server in
				server.creditLimit = 1
				return .proceed
			})

			try await file.write(content, at: 0)

			await connection.close()
			#expect(server.withTree { $0.node(at: "a")?.content } == content)
		}

		@Test(arguments: [false, true])
		func missingCreditsEndConnection(isSignedIn: Bool) async throws {
			let server = SMBServerFake()
			server.creditLimit = isSignedIn ? 1 : 0
			let connection = server.makeConnection()
			if isSignedIn {
				_ = try await connection.session()
				server.creditLimit = 0
				_ = try await connection.open("a", .writing)
			}
			let opening = Task { try await connection.open("b", .writing) }

			await #expect(throws: SMBError.unexpectedResponse) { try await cancellingValue(of: opening) }

			#expect(server.openConnectionCount == 0)
		}

		/// It was never sent, so it can be sent on a new connection, unless a time limit ended the old one.
		@Test(arguments: [false, true])
		func requestWaitingForCreditsEndsWithConnection(isTimeLimit: Bool) async throws {
			let server = SMBServerFake()
			server.creditLimit = 1
			let connection = server.makeConnection(clock: clock)
			let session = try await connection.session()
			server.reactOnce(to: { $0 == .createFile("a") }, with: { _ in .ignore(applied: false) })
			let first = Task { try await connection.open("a", .writing) }
			await waitUntil("the first request") { server.operations.contains(.createFile("a")) }
			// If it starts only after the time limit, the connection would open a new session for it.
			let second = Task { try await isTimeLimit ? session.open("b", .writing) : connection.open("b", .writing) }
			try await Task.sleep(for: .milliseconds(20))

			if isTimeLimit {
				await clock.waitForSleep(of: .seconds(60))
				clock.advance(by: .seconds(60))
			} else {
				server.dropConnections()
			}

			let firstError = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: first) }
			#expect(firstError?.wasSent == true)
			if isTimeLimit {
				let secondError = await #expect(throws: SMBConnectionLostError.self) { try await cancellingValue(of: second) }
				#expect(secondError?.wasSent == false)
				#expect(server.connectionCount == 1)
			} else {
				try await cancellingValue(of: second).close()
				#expect(server.paths == ["b"])
				#expect(server.connectionCount == 2)
			}
		}

		// MARK: - Replies

		@Test
		func repliesInAnotherOrderReachTheirRequests() async throws {
			let server = SMBServerFake()
			server.withTree { tree in ["a", "b"].forEach { tree.addFile($0, $0 + $0) } }
			let connection = server.makeConnection()
			_ = try await connection.session()
			let gate = Gate()
			server.reactOnce(to: { $0 == .open("a") }, with: { _ in .hold(gate) })
			let first = Task { try await connection.open("a", .reading) }
			await waitUntil("the first request") { server.operations.contains(.open("a")) }

			let opening = Task { try await connection.open("b", .reading) }
			let second = try await releasingOnError(first, by: { gate.open() }, { try await cancellingValue(of: opening) })
			gate.open()

			#expect(try await second.read(at: 0, maxLength: 10) == Data("bb".utf8))
			#expect(try await cancellingValue(of: first).read(at: 0, maxLength: 10) == Data("aa".utf8))
		}

		@Test(arguments: ["share", "sealed"])
		func severalRepliesInOneFrameReachTheirRequests(share: String) async throws {
			let server = SMBServerFake()
			server.withTree { tree in ["a", "b"].forEach { tree.addFile($0, $0 + $0) } }
			let connection = server.makeConnection(share: share)
			_ = try await connection.session()
			server.reactOnce(to: { $0 == .open("a") }, with: { _ in .combine })
			let first = Task { try await connection.open("a", .reading) }
			await waitUntil("the first request") { server.operations.contains(.open("a")) }

			let second = try await connection.open("b", .reading)

			#expect(try await second.read(at: 0, maxLength: 10) == Data("bb".utf8))
			#expect(try await cancellingValue(of: first).read(at: 0, maxLength: 10) == Data("aa".utf8))
		}

		/// The interim replies of the sign-in don't count for the keys.
		@Test
		func interimReplyKeepsRequestWaiting() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			server.react = { _, _ in .announce }

			try await expectFileRoundTrip(on: connection, server: server)
		}

		@Test
		func tooLongFrameEndsConnection() async throws {
			let server = SMBServerFake()
			let connection = server.makeConnection()
			_ = try await connection.session()
			server.tamper = { _, reply in reply + Data(count: 70000) }

			await #expect(throws: SMBError.unexpectedResponse) { try await connection.open("a", .writing) }
		}

		// MARK: - Helpers

		private func expectFileRoundTrip(on connection: SMBConnection, server: SMBServerFake, sourceLocation: SourceLocation = #_sourceLocation) async throws {
			let content = Data((0 ..< 100_000).map { UInt8(truncatingIfNeeded: $0) })
			let written = try await connection.open("round trip", .writing)
			try await written.write(content.prefix(60000), at: 0)
			try await written.write(content.dropFirst(60000), at: 60000)
			await written.close()
			let read = try await connection.open("round trip", .reading)
			var data = Data()
			while let block = try await read.read(at: UInt64(data.count), maxLength: 70000) {
				data.append(block)
			}
			await read.close()
			#expect(data == content, sourceLocation: sourceLocation)
			#expect(server.openPaths.isEmpty, sourceLocation: sourceLocation)
		}
	}
}

private extension SMBSession {
	/// Runs the closures on the session's actor. After `onStart`, the actor does nothing else before the request was sent or waits for credits. `onReply` runs right after the reply, usually before the requests that get its credits go on.
	func performObserved(_ request: SMBRequest, onStart: @Sendable () -> Void = {}, onReply: @Sendable () -> Void = {}) async throws -> Data {
		onStart()
		let message = try await perform(request)
		onReply()
		return message
	}
}

enum DowngradeCase {
	case changedAnswer
	case accessDenied
	case unsignedReply
}

enum TamperCase {
	case unsignedReply
	case changedReply

	func apply(to reply: Data) -> Data {
		var reply = reply
		switch self {
		case .unsignedReply:
			reply[16] &= ~0x08
			reply.replaceSubrange(SMBHeader.signatureRange, with: Data(count: 16))
		case .changedReply:
			reply[reply.count - 1] ^= 1
		}
		return reply
	}
}
