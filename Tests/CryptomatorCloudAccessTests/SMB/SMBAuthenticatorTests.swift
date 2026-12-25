//
//  SMBAuthenticatorTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct SMBAuthenticatorTests {
		private let clock = ManualClock()

		// MARK: - Credential

		@Test
		func credentialDecodesWhatItEncoded() throws {
			let credential = SMBCredential(host: "nas.local", port: 1445, share: "Vaults", username: "user", password: "secret", domain: "HOME", identifier: "id")

			let isEqual = try JSONDecoder().decode(SMBCredential.self, from: JSONEncoder().encode(credential)) == credential

			#expect(isEqual)
			#expect(SMBCredential(host: "nas", share: "s", username: "u", password: "p").port == 445)
		}

		// MARK: - Checking a Credential

		@Test(arguments: SMBServerProfile.allCases)
		func acceptedCredentialReturnsAndClosesConnection(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)

			try await verify(share: "share", on: server)

			await waitUntil("the end of the connection") { server.openConnectionCount == 0 }
			#expect(!server.operations.contains(.open("")))
		}

		@Test(arguments: [("nothing", SMBAuthenticatorError.shareNotFound), ("IPC$", .shareNotFound), ("denied", .shareAccessDenied)])
		func refusedShareThrows(share: String, error: SMBAuthenticatorError) async {
			await #expect(throws: error) { try await verify(share: share, on: SMBServerFake()) }
		}

		@Test
		func wrongPasswordThrowsUnauthorized() async {
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(share: "share", password: "wrong", on: SMBServerFake()) }
		}

		@Test
		func unreachableServerThrowsNoInternetConnection() async {
			let server = SMBServerFake()
			server.connectError = TCPConnectionError.unreachable(underlying: POSIXError(.ECONNREFUSED))

			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(share: "share", on: server) }
			#expect(server.requests.isEmpty)
		}

		@Test
		func deniedLocalNetworkThrows() async {
			let server = SMBServerFake()
			server.connectError = LocalNetworkAccessDeniedError()

			await #expect(throws: SMBAuthenticatorError.localNetworkAccessDenied) { try await verify(share: "share", on: server) }
		}

		@Test
		func guestOnlyServerThrows() async {
			var configuration = SMBServerConfiguration()
			configuration.admitsOnlyGuests = true

			await #expect(throws: SMBAuthenticatorError.guestAccessOnly) { try await verify(share: "share", on: SMBServerFake(configuration)) }
		}

		@Test
		func serverWithOnlySMB1Throws() async {
			var configuration = SMBServerConfiguration()
			configuration.speaksOnlySMB1 = true
			let server = SMBServerFake(configuration)

			await #expect(throws: SMBAuthenticatorError.unsupportedProtocolVersion) { try await verify(share: "share", on: server) }
			#expect(server.connectionCount == 2)
		}

		/// The second connection is accepted, but the first message of SMB 1 gets no answer.
		@Test
		func silentServerIsNotTakenForOneWithSMB1Only() async {
			let server = SMBServerFake()
			server.react = { _, _ in .cut(applied: false) }
			server.tamperRequest = { [weak server] frame in
				if frame.starts(with: [0xFF]) {
					server?.silenceConnections()
				}
				return frame
			}
			let checking = Task { try await verify(share: "share", on: server) }
			await clock.waitForSleep(of: .seconds(10))

			clock.advance(by: .seconds(10))

			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: checking) }
			#expect(server.connectionCount == 2)
		}

		@Test
		func cancelledCheckThrowsCancellationError() async {
			let server = SMBServerFake()
			let canceller = TaskCanceller<Void>()
			server.react = { _, _ in
				canceller.cancel()
				return .cut(applied: false)
			}
			let cancelled = Task {
				withUnsafeCurrentTask { $0?.cancel() }
				_ = try await listShares(on: server)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: cancelled) }
			#expect(server.connectionCount == 0)
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await verify(share: "share", on: server) }) }
			#expect(server.connectionCount == 1)
		}

		@Test
		func checkCancelledDuringLoginThrowsCancellationError() async {
			let server = SMBServerFake()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { if case .treeConnect = $0 { true } else { false } }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await verify(share: "share", on: server) }) }
			#expect(server.connectionCount == 1)
			#expect(server.openConnectionCount == 0)
		}

		@Test(arguments: [false, true])
		func checkCancelledDuringQuestionForSMB1ThrowsCancellationError(isAnswered: Bool) async {
			var configuration = SMBServerConfiguration()
			configuration.speaksOnlySMB1 = isAnswered
			let server = SMBServerFake(configuration)
			let canceller = TaskCanceller<Void>()
			server.react = { _, _ in .cut(applied: false) }
			server.tamperRequest = { frame in
				if frame.starts(with: [0xFF]) {
					canceller.cancel()
				}
				return frame
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await verify(share: "share", on: server) }) }
			#expect(server.connectionCount == 2)
		}

		@Test
		func listCancelledDuringLoginAsksForNoShares() async {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = []
			let server = SMBServerFake(configuration)
			let canceller = TaskCanceller<Void>()
			server.react = { request, _ in
				if case .treeConnect = request.operation {
					canceller.cancel()
				}
				return .proceed
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { _ = try await listShares(on: server) }) }
			#expect(!server.operations.contains { if case .open = $0 { true } else { false } })
		}

		/// A server that ends the connection for another reason isn't taken for one with SMB 1 only.
		@Test
		func droppedNegotiationOfOtherServerThrowsNoInternetConnection() async {
			let server = SMBServerFake()
			server.react = { _, _ in .cut(applied: false) }

			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(share: "share", on: server) }
			#expect(server.connectionCount == 2)
		}

		@Test
		func dropAfterNegotiationIsNotTriedWithSMB1() async {
			let server = SMBServerFake()
			server.react = { request, _ in request.operation == .negotiate ? .proceed : .cut(applied: false) }

			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(share: "share", on: server) }
			#expect(server.connectionCount == 1)
		}

		@Test
		func otherRefusalOfLoginStaysRaw() async {
			let server = SMBServerFake()
			server.react = { request, _ in
				if case .sessionSetup = request.operation { .fail(.accessDenied) } else { .proceed }
			}

			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await verify(share: "share", on: server) }
			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await listShares(on: server) }
		}

		@Test
		func otherRefusalOfShareStaysRaw() async {
			let server = SMBServerFake()
			server.react = { request, _ in
				if case .treeConnect = request.operation { .fail(.objectNameNotFound) } else { .proceed }
			}

			await #expect(throws: SMBError.status(SMBStatus.objectNameNotFound.rawValue)) { try await verify(share: "share", on: server) }
		}

		// MARK: - Listing Shares

		private static let shares = [
			SMBShareList.Share(name: "Vaults", type: 0),
			SMBShareList.Share(name: "C$", type: 0x8000_0000),
			SMBShareList.Share(name: "Printer", type: 1),
			SMBShareList.Share(name: "IPC$", type: 0x8000_0003),
			SMBShareList.Share(name: "other’s Public Folder", type: 0),
			SMBShareList.Share(name: "Vaults", type: 0x4000_0000)
		]

		@Test(arguments: [50, 1000])
		func listedSharesHoldFilesAndAreUnique(fragmentLength: Int) async throws {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = Self.shares
			configuration.listFragmentLength = fragmentLength
			let server = SMBServerFake(configuration)

			#expect(try await listShares(on: server) == ["Vaults", "other’s Public Folder"])
			await waitUntil("the end of the connection") { server.openConnectionCount == 0 }
		}

		/// The answer is longer than what the server returns at once, so the client has to read on.
		@Test
		func longListIsReadToItsEnd() async throws {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = (0 ..< 500).map { SMBShareList.Share(name: "Share \($0)", type: 0) }

			#expect(try await listShares(on: SMBServerFake(configuration)) == (0 ..< 500).map { "Share \($0)" })
		}

		@Test(arguments: [1, 2])
		func disconnectedPipeIsTriedAgainOnce(failureCount: Int) async throws {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = Self.shares
			let server = SMBServerFake(configuration)
			server.react = { request, _ in request.operation == .callPipe && request.connection < failureCount ? .fail(.pipeDisconnected) : .proceed }

			if failureCount == 1 {
				#expect(try await listShares(on: server) == ["Vaults", "other’s Public Folder"])
			} else {
				await #expect(throws: SMBError.status(SMBStatus.pipeDisconnected.rawValue)) { try await listShares(on: server) }
			}
			#expect(server.connectionCount == 2)
		}

		/// The user named no share, so its refusal is no error about one.
		@Test(arguments: [SMBStatus.accessDenied, .badNetworkName, .pipeDisconnected])
		func refusedConnectionToPipeStaysRawAndIsNotTriedAgain(status: SMBStatus) async {
			let server = SMBServerFake()
			server.react = { request, _ in
				if case .treeConnect = request.operation { .fail(status) } else { .proceed }
			}

			await #expect(throws: SMBError.status(status.rawValue)) { try await listShares(on: server) }
			#expect(server.connectionCount == 1)
		}

		/// A second login with a wrong password would lock the account sooner.
		@Test
		func listWithWrongPasswordIsNotTriedAgain() async {
			let server = SMBServerFake()

			await #expect(throws: CloudProviderError.unauthorized) { try await listShares(on: server, password: "wrong") }
			#expect(server.connectionCount == 1)
		}

		@Test
		func listCancelledAtDisconnectedPipeIsNotTriedAgain() async {
			let server = SMBServerFake()
			let canceller = TaskCanceller<Void>()
			server.react = { request, _ in
				guard request.operation == .callPipe else {
					return .proceed
				}
				canceller.cancel()
				return .fail(.pipeDisconnected)
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { _ = try await listShares(on: server) }) }
			#expect(server.connectionCount == 1)
		}

		@Test
		func endlessListIsRefused() async {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = (0 ..< 20000).map { SMBShareList.Share(name: "Share \($0)", type: 0) }
			configuration.listFragmentLength = 4000

			await #expect(throws: SMBError.unexpectedResponse) { try await listShares(on: SMBServerFake(configuration)) }
		}

		@Test
		func refusedListThrowsButTypedShareWorks() async throws {
			var configuration = SMBServerConfiguration()
			configuration.sharesInList = nil
			let server = SMBServerFake(configuration)

			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await listShares(on: server) }
			#expect(server.connectionCount == 1)
			try await verify(share: "share", on: server)
		}

		@Test
		func incompleteOrMalformedListIsRefused() throws {
			let stub = SMBShareListFake.encodeStub(Self.shares)

			#expect(try SMBShareList.decodeShares(stub) == Self.shares)
			#expect(throws: SMBError.unexpectedResponse) { try SMBShareList.decodeShares(SMBShareListFake.encodeStub(Self.shares, returnCode: 234)) }
			for length in 0 ..< stub.count {
				#expect(throws: SMBError.unexpectedResponse, "\(length)") { try SMBShareList.decodeShares(stub.prefix(length)) }
			}
			// Both counts of the entries claim more than memory could hold.
			var hugeStub = stub
			hugeStub.replaceSubrange(12 ..< 16, with: Data(repeating: 0xFF, count: 4))
			hugeStub.replaceSubrange(20 ..< 24, with: Data(repeating: 0xFF, count: 4))
			#expect(throws: SMBError.unexpectedResponse) { try SMBShareList.decodeShares(hugeStub) }
		}

		// MARK: - Helpers

		private func verify(share: String, password: String = "secret", on server: SMBServerFake) async throws {
			let credential = SMBCredential(host: "fake", share: share, username: "user", password: password)
			try await SMBAuthenticator.verifyCredential(credential, timing: clock.timing) { server.makeTransport() }
		}

		private func listShares(on server: SMBServerFake, password: String = "secret") async throws -> [String] {
			let account = SMBAccount(host: "fake", port: 445, username: "user", password: password, domain: nil)
			return try await SMBAuthenticator.listShares(of: account, timing: clock.timing) { server.makeTransport() }
		}
	}
}
