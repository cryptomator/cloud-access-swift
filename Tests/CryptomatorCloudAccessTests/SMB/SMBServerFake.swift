//
//  SMBServerFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import os
@testable import CryptomatorCloudAccessCore

/// The server whose behavior `SMBServerFake` reproduces, as observed on Samba 4.25.4 and on the server of macOS 27.2.1.
enum SMBServerProfile: CaseIterable {
	case samba
	case apple
}

/// How the server answers to logins and what it offers.
struct SMBServerConfiguration {
	var profile = SMBServerProfile.samba
	var dialects: [SMBDialect] = SMBDialect.allCases
	var ciphers: [SMBCipher] = [.aes128GCM, .aes128CCM]
	var supportsMultipleCredits = true
	var username = "user"
	var password = "secret"
	var admitsOnlyGuests = false
	var encryptsSessions = false
	/// Whether the reply to an encrypted request is encrypted. If not, it is signed.
	var encryptsReplies = true
	var speaksOnlySMB1 = false
	/// Whether the reply to the creation of an item calls it a reparse point. A file system filter of Windows could cause that (unobserved).
	var marksNewItemsAsReparsePoints = false
	var shares = [SMBShareFake(name: "share"), SMBShareFake(name: "sealed", encryptsData: true), SMBShareFake(name: "denied", refusal: .accessDenied), SMBShareFake(name: "IPC$", type: .pipe)]
	/// The answer to `NetrShareEnum`, or `nil` if the server refuses the call.
	var sharesInList: [SMBShareList.Share]? = []
	/// The length of the fragments of that answer.
	var listFragmentLength = 1000

	static func make(_ profile: SMBServerProfile) -> SMBServerConfiguration {
		var configuration = SMBServerConfiguration(profile: profile)
		if profile == .apple {
			configuration.dialects.removeAll { $0 == .smb311 }
			configuration.ciphers = [.aes128CCM]
		}
		return configuration
	}
}

struct SMBShareFake {
	let name: String
	var type = SMBShareAddress.ShareType.disk
	var encryptsData = false
	var refusal: SMBStatus?
}

/// A request as the server understood it.
struct SMBRequestRecord: Equatable, CustomStringConvertible {
	enum Operation: Equatable {
		case negotiate
		case sessionSetup(previousSessionID: UInt64)
		case treeConnect(String)
		case open(String)
		case createFile(String)
		case createFolder(String)
		case close(String)
		case flush(String)
		case read(String)
		case write(String, count: Int)
		case list(String)
		case query(String, SMBFileInformationClass)
		case mark(String)
		case unmark(String)
		case rename(String, to: String, replaceExisting: Bool)
		case validateNegotiation
		case callPipe
		case echo
	}

	let operation: Operation
	let connection: Int
	let messageID: UInt64
	let creditCharge: UInt16
	let isSigned: Bool
	let isEncrypted: Bool

	var description: String {
		return "\(connection): \(operation)"
	}
}

/// What the server does with a request. `proceed` applies and answers it as usual.
enum SMBRequestReaction {
	case proceed
	/// Applies nothing and answers with the status.
	case fail(SMBStatus)
	/// Ends the connection, before or after it applied the request.
	case cut(applied: Bool)
	/// Never answers.
	case ignore(applied: Bool)
	/// Applies the request and answers once the gate opens.
	case hold(Gate)
	/// Announces the answer with an interim reply first.
	case announce
	/// Keeps the reply back and sends it in one frame with the reply to the next request.
	case combine
}

/**
 An SMB server in memory, with one set of files for all of its disk shares. It keeps the state that the protocol prescribes, so that a wrong sequence of requests has the same effect as on a server: open files, their sharing, the marks for deletion, credits and message IDs.

 Tests read `paths` and `requests`, which show everything, also what a provider hides.
 */
final class SMBServerFake: @unchecked Sendable {
	let lock = NSRecursiveLock()
	let configuration: SMBServerConfiguration
	let tree: SMBTreeFake

	/// Decides about each request before the server applies it. It may change the files, like another client would.
	var react: @Sendable (SMBRequestRecord, SMBServerFake) -> SMBRequestReaction {
		get { lock.withLock { storedReact } }
		set { lock.withLock { storedReact = newValue } }
	}

	/// Changes the bytes of a reply on their way to the client, after the server signed them.
	var tamper: @Sendable (SMBRequestRecord, Data) -> Data {
		get { lock.withLock { storedTamper } }
		set { lock.withLock { storedTamper = newValue } }
	}

	/// Changes the bytes of a request on their way to the server.
	var tamperRequest: @Sendable (Data) -> Data {
		get { lock.withLock { storedTamperRequest } }
		set { lock.withLock { storedTamperRequest = newValue } }
	}

	/// The error of every connection attempt.
	var connectError: (any Error)? {
		get { lock.withLock { storedConnectError } }
		set { lock.withLock { storedConnectError = newValue } }
	}

	/// Whether a listing starts over at its end.
	var repeatsListings = false
	/// The most credits that a client holds at a time.
	var creditLimit = 512
	/// The most bytes that a `WRITE` takes.
	var maxWrittenCount = Int.max
	/// How many bytes more than it should a `READ` returns and a `WRITE` confirms.
	var surplusCount = 0
	/// The GUID that the server tells the clients. Another one makes it another server.
	var guid = UUID()

	private var storedReact: @Sendable (SMBRequestRecord, SMBServerFake) -> SMBRequestReaction = { _, _ in .proceed }
	private var storedTamper: @Sendable (SMBRequestRecord, Data) -> Data = { $1 }
	private var storedTamperRequest: @Sendable (Data) -> Data = { $0 }
	private var storedConnectError: (any Error)?
	private var storedClosedTransportCount = 0
	private var storedRequests = [SMBRequestRecord]()
	private var connections = [SMBServerConnection]()
	private var nextSessionID: UInt64 = 0x1000

	init(_ configuration: SMBServerConfiguration = SMBServerConfiguration()) {
		self.configuration = configuration
		self.tree = SMBTreeFake(profile: configuration.profile)
	}

	convenience init(_ profile: SMBServerProfile) {
		self.init(.make(profile))
	}

	var requests: [SMBRequestRecord] {
		return lock.withLock { storedRequests }
	}

	var operations: [SMBRequestRecord.Operation] {
		return requests.map(\.operation)
	}

	func forgetRequests() {
		lock.withLock { storedRequests = [] }
	}

	var openConnectionCount: Int {
		return lock.withLock { connections.count { !$0.isClosed } }
	}

	/// How many connections the client has closed, also after the server ended them.
	var closedTransportCount: Int {
		return lock.withLock { storedClosedTransportCount }
	}

	var connectionCount: Int {
		return lock.withLock { connections.count }
	}

	func makeTransport() -> any TCPTransport {
		return SMBTransportFake(server: self)
	}

	/// Ends every connection as the server does when it restarts.
	func dropConnections() {
		lock.withLock {
			connections.forEach { $0.end() }
		}
	}

	/// Makes the open connections lose everything that the client sends, also their end, as if the network were gone without notice.
	func silenceConnections() {
		lock.withLock {
			connections.forEach { $0.isSilent = true }
		}
	}

	/// Sends bytes to the client that answer no request.
	func sendUnsolicited(_ message: Data) {
		lock.withLock {
			connections.last?.transport?.deliver(SMBFrame.header(forLength: message.count) + message)
		}
	}

	fileprivate func accept(_ transport: SMBTransportFake) throws -> SMBServerConnection {
		return try lock.withLock {
			if let storedConnectError {
				throw storedConnectError
			}
			let connection = SMBServerConnection(server: self, transport: transport, index: connections.count)
			connections.append(connection)
			return connection
		}
	}

	fileprivate func transportWasClosed() {
		lock.withLock { storedClosedTransportCount += 1 }
	}

	func makeSessionID() -> UInt64 {
		nextSessionID += 1
		return nextSessionID
	}

	/// Ends the session of an earlier connection, as a server does for a client that names it when it reconnects.
	func endSession(withID id: UInt64) {
		connections.filter { $0.sessionID == id && id != 0 }.forEach { $0.end() }
	}

	func reaction(to request: SMBRequestRecord) -> SMBRequestReaction {
		storedRequests.append(request)
		return storedReact(request, self)
	}

	func tampered(_ message: Data, answering request: SMBRequestRecord) -> Data {
		return storedTamper(request, message)
	}
}

/// The client's end of a connection to `SMBServerFake`.
final class SMBTransportFake: TCPTransport, @unchecked Sendable {
	private let server: SMBServerFake
	private let lock = NSLock()
	private var connection: SMBServerConnection?
	private var received = Data()
	private var sent = Data()
	private var error: (any Error)?
	private var isClosed = false
	private var reader: Reader?

	private struct Reader {
		let count: Int
		let isExact: Bool
		let continuation: CheckedContinuation<Data, any Error>
	}

	init(server: SMBServerFake) {
		self.server = server
	}

	func connect(host: String, port: UInt16, timeout: Duration) async throws {
		let connection = try server.accept(self)
		lock.withLock { self.connection = connection }
	}

	func read(exactly count: Int) async throws -> Data {
		return try await read(count, isExact: true)
	}

	func read(atMost count: Int) async throws -> Data {
		return try await read(count, isExact: false)
	}

	private func read(_ count: Int, isExact: Bool) async throws -> Data {
		return try await withCheckedThrowingContinuation { continuation in
			lock.withLock { reader = Reader(count: count, isExact: isExact, continuation: continuation) }
			resumeReader()
		}
	}

	func write(_ data: Data) async throws {
		let connection = try lock.withLock {
			if let error {
				throw error
			}
			return self.connection
		}
		server.lock.withLock {
			sent.append(data)
			while sent.count >= SMBFrame.headerLength, let length = try? SMBFrame.length(fromHeader: Data(sent.prefix(4))), sent.count >= 4 + length {
				let frame = Data(sent.dropFirst(4).prefix(length))
				sent = Data(sent.dropFirst(4 + length))
				connection?.receive(server.tamperRequest(frame))
			}
		}
	}

	func close() {
		let (connection, isFirstCall) = lock.withLock {
			error = error ?? TCPConnectionError.unreachable(underlying: POSIXError(.ECANCELED))
			defer { isClosed = true }
			return (self.connection, !isClosed)
		}
		if isFirstCall {
			server.transportWasClosed()
		}
		server.lock.withLock { connection?.closedByClient() }
		resumeReader()
	}

	func deliver(_ data: Data) {
		lock.withLock { received.append(data) }
		resumeReader()
	}

	func endByServer() {
		lock.withLock { error = error ?? TCPConnectionError.closedByPeer }
		resumeReader()
	}

	private func resumeReader() {
		let resumption: (() -> Void)? = lock.withLock {
			guard let reader else {
				return nil
			}
			if received.count >= (reader.isExact ? reader.count : 1) {
				let data = Data(received.prefix(reader.count))
				received = Data(received.dropFirst(data.count))
				self.reader = nil
				return { reader.continuation.resume(returning: data) }
			}
			guard let error else {
				return nil
			}
			self.reader = nil
			return { reader.continuation.resume(throwing: error) }
		}
		resumption?()
	}
}
