//
//  SFTPAuthenticatorTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension UnitTests {
	struct SFTPAuthenticatorTests {
		private static let otherHostKey = SFTPHostKey(data: SFTPServerFake.hostKey(ofType: "ssh-ed25519", seed: 2))

		private func verify(_ credential: SFTPCredential = SFTPServerFake.credential(), on server: SFTPServerFake) async throws {
			try await SFTPAuthenticator.verifyCredential(credential) { try server.makeConnection() }
		}

		@Test
		func fetchHostKeySendsNothingOfALogin() async throws {
			let server = SFTPServerFake()
			let hostKey = try await SFTPAuthenticator.fetchHostKey(host: "example.com", port: 22) { try server.makeConnection() }
			#expect(hostKey.data == SFTPServerFake.hostKey(ofType: "ssh-ed25519"))
			#expect(server.log == ["connect", "handshake"])
		}

		/// The request for the login methods already names the user.
		@Test
		func changedHostKeyEndsTheLoginBeforeTheUsernameIsSent() async {
			let server = SFTPServerFake()
			let credential = SFTPServerFake.credential(hostKey: SFTPAuthenticatorTests.otherHostKey)
			await #expect(throws: SFTPError.hostKeyMismatch) { try await verify(credential, on: server) }
			await #expect(throws: SFTPError.hostKeyMismatch) { try await server.makeProvider(credential: credential).fetchItemMetadata(at: .root) }
			#expect(server.log == ["connect", "handshake", "connect", "handshake"])
		}

		@Test
		func hostKeyOfTheStoredTypeIsPreferred() async throws {
			let server = SFTPServerFake { $0.hostKeys["ssh-rsa"] = SFTPServerFake.hostKey(ofType: "ssh-rsa") }
			try await verify(SFTPServerFake.credential(hostKey: SFTPHostKey(data: SFTPServerFake.hostKey(ofType: "ssh-rsa"))), on: server)
			try await verify(on: server)
		}

		@Test
		func acceptsServerWithoutLogin() async throws {
			let server = SFTPServerFake { $0.methods = nil }
			try await verify(on: server)
			#expect(server.log(startingWith: "login").isEmpty)
		}

		@Test
		func acceptsKeyAndClosesTheConnection() async throws {
			let server = SFTPServerFake()
			try await verify(SFTPServerFake.credential(authentication: .privateKey("valid", passphrase: nil)), on: server)
			#expect(server.openConnectionCount == 0)
			#expect(server.leaks.isEmpty)
		}

		@Test(arguments: [
			(SFTPAuthentication.privateKey("unreadable", passphrase: "wrong"), SFTPError.privateKeyUnreadable),
			(.privateKey("outdated", passphrase: nil), .noCommonAlgorithm)
		])
		func unusableKey(authentication: SFTPAuthentication, expected: SFTPError) async {
			let server = SFTPServerFake()
			await #expect(throws: expected) { try await verify(SFTPServerFake.credential(authentication: authentication), on: server) }
			#expect(server.log(startingWith: "login").isEmpty)
		}

		@Test(arguments: ["password", "keyboard-interactive", "password,keyboard-interactive", "publickey"])
		func wrongPassword(methods: String) async {
			let server = SFTPServerFake { $0.methods = methods }
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .password("wrong")), on: server) }
		}

		@Test
		func unknownKey() async {
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .privateKey("unknown", passphrase: nil)), on: SFTPServerFake()) }
		}

		/// libssh2 reports the first factor as rejected, and only the server's list of methods shows that it was accepted.
		@Test(arguments: [
			("publickey", SFTPAuthentication.privateKey("valid", passphrase: nil), "keyboard-interactive"),
			("password", .password("secret"), "keyboard-interactive"),
			("password,keyboard-interactive", .password("secret"), "publickey"),
			("keyboard-interactive", .password("secret"), "publickey")
		])
		func secondFactorIsNoRejection(methods: String, authentication: SFTPAuthentication, secondFactorMethods: String) async {
			let server = SFTPServerFake {
				$0.methods = methods
				$0.secondFactorMethods = secondFactorMethods
			}
			await #expect(throws: SFTPError.additionalAuthenticationRequired) { try await verify(SFTPServerFake.credential(authentication: authentication), on: server) }
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .password("wrong")), on: SFTPServerFake { $0.secondFactorMethods = secondFactorMethods }) }
		}

		@Test(arguments: ["", "publickey"])
		func fewerMethodsAfterARejectionAreNoSecondFactor(methods: String) async {
			let server = SFTPServerFake {
				$0.methods = "password,publickey"
				$0.methodsAfterRejection = methods
			}
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .password("wrong")), on: server) }
		}

		@Test
		func changedHostKeyAfterARejectionIsNoRejection() async {
			let server = SFTPServerFake()
			server.fail("methods", occurrence: 2, .changeHostKey)
			await #expect(throws: SFTPError.hostKeyMismatch) { try await verify(SFTPServerFake.credential(authentication: .privateKey("unknown", passphrase: nil)), on: server) }
		}

		/// The server can end the connection after too many attempts.
		@Test
		func rejectionStandsIfTheServerNamesNoMethodsAfterIt() async {
			let server = SFTPServerFake()
			server.fail("methods", occurrence: 2, .cutBefore)
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .privateKey("unknown", passphrase: nil)), on: server) }
		}

		@Test
		func cancelledLoginEndsWithoutSigningInFurther() async {
			let server = SFTPServerFake()
			server.fail("login password", .hold)
			let task = Task { try await verify(on: server) }
			await server.waitForRequests("login password", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.openConnectionCount == 0)
			#expect(server.leaks.isEmpty)
		}

		/// The server accepts the login, but can't start its SFTP process.
		@Test
		func missingSFTPProcessIsNoLostConnection() async {
			let server = SFTPServerFake()
			server.fail("openChannel", .failAfter(LIBSSH2_ERROR_SOCKET_RECV))
			await #expect(throws: SFTPError.protocolError(code: LIBSSH2_ERROR_SOCKET_RECV)) { try await verify(on: server) }
		}

		@Test
		func outdatedServer() async {
			let server = SFTPServerFake { $0.isOutdated = true }
			await #expect(throws: SFTPError.noCommonAlgorithm) { try await verify(on: server) }
			await #expect(throws: SFTPError.noCommonAlgorithm) { try await server.makeProvider().fetchItemMetadata(at: .root) }
		}

		/// libssh2 reports a lost answer with the same codes as a rejection.
		@Test(arguments: ["handshake", "methods", "login password", "openChannel", "realpath", "stat /home"], [SFTPFault.cutBefore, .cutAfter, .disconnect])
		func interruptedLoginIsNoRejection(request: String, fault: SFTPFault) async {
			let server = SFTPServerFake()
			server.fail(request, fault)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(on: server) }
			#expect(server.leaks.isEmpty)
		}

		@Test
		func answerCountsIfTheServerClosesRightAfterIt() async {
			let rejectingServer = SFTPServerFake { $0.methods = "password" }
			rejectingServer.fail("login password", .closeAfterAnswer)
			await #expect(throws: CloudProviderError.unauthorized) { try await verify(SFTPServerFake.credential(authentication: .password("wrong")), on: rejectingServer) }
			let outdatedServer = SFTPServerFake { $0.isOutdated = true }
			outdatedServer.fail("handshake", .closeAfterAnswer)
			await #expect(throws: SFTPError.noCommonAlgorithm) { try await verify(on: outdatedServer) }
		}

		// MARK: - Prompt

		@Test(arguments: [[[false]], [[], [false], []]])
		func promptGetsThePassword(rounds: [[Bool]]) async throws {
			let server = SFTPServerFake {
				$0.methods = "keyboard-interactive"
				$0.promptRounds = rounds
			}
			try await verify(on: server)
			#expect(server.promptAnswers == rounds.map { $0.map { _ in "secret" } })
		}

		@Test(arguments: [
			([[true]], [[""]]),
			([[false, false]], [["", ""]]),
			([[false], [false]], [["secret"], [""]]),
			([[false], [true]], [["secret"], [""]]),
			([[true], [false]], [[""], [""]])
		])
		func promptForMoreThanThePasswordIsRefused(rounds: [[Bool]], answers: [[String]]) async {
			let server = SFTPServerFake {
				$0.methods = "keyboard-interactive"
				$0.promptRounds = rounds
			}
			await #expect(throws: SFTPError.additionalAuthenticationRequired) { try await verify(on: server) }
			#expect(server.promptAnswers == answers)
		}

		@Test
		func promptIsTriedAfterARejectedPassword() async throws {
			let server = SFTPServerFake { $0.acceptsPasswordMethod = false }
			try await verify(on: server)
			#expect(server.log(startingWith: "login") == ["login password", "login prompt", "login prompt"])
		}

		@Test
		func changedHostKeyAfterAnotherQuestionIsNoSecondFactor() async {
			let server = SFTPServerFake {
				$0.methods = "keyboard-interactive"
				$0.promptRounds = [[true]]
			}
			server.fail("login prompt", occurrence: 2, .changeHostKey)
			await #expect(throws: SFTPError.hostKeyMismatch) { try await verify(on: server) }
		}

		@Test
		func interruptedPromptIsALostConnection() async {
			let server = SFTPServerFake {
				$0.methods = "keyboard-interactive"
				$0.promptRounds = [[true]]
			}
			server.fail("login prompt", occurrence: 2, .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(on: server) }
		}

		// MARK: - Server

		@Test(arguments: ["/home/file", "/home/missing", "/home/file/below"])
		func unusableBasePath(basePath: String) async {
			let server = SFTPServerFake { $0.files.addFile("/home/file") }
			let credential = SFTPServerFake.credential(basePath: CloudPath(basePath))
			await #expect(throws: SFTPError.basePathNotFound) { try await verify(credential, on: server) }
			await #expect(throws: SFTPError.basePathNotFound) { try await server.makeProvider(credential: credential).fetchItemMetadata(at: CloudPath("/a")) }
		}

		@Test
		func unreachableServer() async {
			let server = SFTPServerFake { $0.connectErrors = [TCPConnectionError.timedOut, TCPConnectionError.timedOut] }
			await #expect(throws: CloudProviderError.noInternetConnection) { try await verify(on: server) }
			await #expect(throws: CloudProviderError.noInternetConnection) { try await SFTPAuthenticator.fetchHostKey(host: "example.com", port: 22) { try server.makeConnection() } }
			#expect(server.withState { $0.connectTimeout } == .seconds(10))
		}

		@Test
		func deniedLocalNetwork() async {
			let server = SFTPServerFake { $0.connectErrors = [LocalNetworkAccessDeniedError(), LocalNetworkAccessDeniedError()] }
			await #expect(throws: SFTPError.localNetworkAccessDenied) { try await verify(on: server) }
			// The provider reports an unreachable server instead, because a vault's folder delete stops on that error.
			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().fetchItemMetadata(at: .root) }
		}

		@Test
		func loginEndsAfterThirtySeconds() async {
			let server = SFTPServerFake()
			let clock = SSHClockFake()
			server.fail("login password", .silence)
			let task = Task { try await SFTPAuthenticator.verifyCredential(SFTPServerFake.credential()) { try server.makeConnection(timing: clock.timing) } }
			await clock.waitForSleeper(lasting: .seconds(30))
			clock.advance(by: .seconds(30))
			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: task) }
		}
	}
}
