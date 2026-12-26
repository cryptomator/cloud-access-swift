//
//  SFTPServerFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessSFTP

/// A request, as the log and the faults name it, e.g., `rename /home/a /home/b`.
struct SFTPRequest {
	/// What the request does. It runs once the bytes of the request arrive.
	typealias Action = (inout SFTPServerFake.State) throws -> SFTPReply

	let name: String
	/// The channel, or `nil` for a request that belongs to none.
	let channel: Int?
	/// The bytes that the request sends in addition to its header.
	var length = 0
	/// The paths of a plain rename, which `SFTPFault.cutInMiddleOfRename` runs in two halves.
	var renamedPaths: (source: [UInt8], target: [UInt8])?
	let action: Action
}

enum SFTPReply {
	case done
	case handle(Int)
	case data(Data)
	case endOfFile
	case attributes(SFTPAttributes)
	case entries([SFTPFolderEntry])
	case path([UInt8])
	case byteCount(UInt64)
	case status(UInt32)
	/// An error code of libssh2.
	case code(Int32)
	case hostKey(Data)
	case methods(String?)
	/// A round of a prompt, with whether the answer to each question is visible.
	case questions([Bool])
}

/// What goes wrong with a request.
enum SFTPFault: Sendable {
	/// The connection ends before the request arrives.
	case cutBefore
	/// The server runs the request, but the connection ends before its answer.
	case cutAfter
	/// The connection ends, and the server runs the request only once the client has connected again.
	case runAfterReconnect
	/// The connection ends in the middle of a plain rename, whose second half runs only once the client has connected again.
	case cutInMiddleOfRename
	/// The server answers and closes the connection right after it.
	case closeAfterAnswer
	/// The server never answers.
	case silence
	/// The answer waits until `releaseHeldAnswers()`.
	case hold
	/// The server sends a disconnect message instead of an answer.
	case disconnect
	/// The server renews the keys and presents another host key before it answers.
	case changeHostKey
	case refuse(UInt32)
	/// The server runs the request, but libssh2 fails with this code instead of returning the answer.
	case failAfter(Int32)
	/// The server reports the end of the file, although there is more.
	case endOfFile
	/// The server behaves differently from this request on.
	case reconfigure(@Sendable (inout SFTPServerFake.State) -> Void)
	/// Another client acts right before the request.
	case otherClient(@Sendable (inout SFTPFileSystemFake) -> Void)
}

/**
 An SSH server in memory. It replaces libssh2 and the network, so that the connection's own code runs unchanged.

 Requests and answers cross the transport as frames that only name an entry of the server's tables. So answers can arrive split, and any call can take the answer to another call off the network.
 */
final class SFTPServerFake: Sendable {
	struct LogEntry {
		let connection: Int
		let name: String
	}

	/// What the server sends without being asked.
	enum Flood {
		/// Bytes that libssh2 only keeps.
		case unusedBytes
		/// Requests that libssh2 answers on its own.
		case requests
	}

	struct State {
		var files = SFTPFileSystemFake()
		var hostKeys = ["ssh-ed25519": SFTPServerFake.hostKey(ofType: "ssh-ed25519")]
		var isOutdated = false
		var methods: String? = "publickey,password,keyboard-interactive"
		/// The methods for a second factor, which the server asks for after it accepted the first one.
		var secondFactorMethods: String?
		/// The methods that are left after a rejected login, if they differ from those before.
		var methodsAfterRejection: String?
		var password = "secret"
		var acceptsPasswordMethod = true
		/// The rounds of the prompt, after which the server checks whether one of the answers was the password.
		var promptRounds = [[false]]
		var maxChannelCount = 10
		var supportsReplace = true
		var synchronizeStatus: UInt32 = 0
		var reportsSize = true
		var reportsDate = true
		var bytesPerAttempt = Int.max
		/// How often the server has ended all open channels. A channel that was opened before the last time is ended.
		fileprivate(set) var channelEndCount = 0
		var connectErrors = [any Error]()
		/// Whether requests of an ended connection run only at `finishLateActions()` instead of the next login.
		var delaysLateActions = false
		/// Chooses a fault for a request, unless `fail(_:occurrence:_:)` did.
		var chooseFault: ((String) -> SFTPFault?)?
		/// Runs after everything that can have changed the files.
		var didRun: ((SFTPFileSystemFake) -> Void)?

		fileprivate(set) var log = [LogEntry]()
		fileprivate(set) var connectionCount = 0
		fileprivate(set) var leaks = [String]()
		fileprivate(set) var promptAnswers = [[String]]()
		fileprivate(set) var connectTimeout: Duration?
		fileprivate(set) var floodedByteCount = 0
		/// While it is set, no byte of the client leaves.
		fileprivate(set) var holdsWrites = false
		var flood: Flood?
		fileprivate var faults = [(prefix: String, occurrence: Int, fault: SFTPFault)]()
		fileprivate var requests = [UInt64: SFTPRequest]()
		fileprivate var replies = [UInt64: SFTPReply]()
		fileprivate var lateActions = [(inout State) -> Void]()
		fileprivate var heldFrames = [(name: String, transport: SFTPTransportFake, frame: Data)]()
		fileprivate var transports = [Int: SFTPTransportFake]()
		fileprivate var nextToken: UInt64 = 1
		fileprivate var handles = [Int: (node: SFTPNodeFake, entries: [SFTPFolderEntry]?)]()
	}

	private let state = OSAllocatedUnfairLock(uncheckedState: State())

	init(_ configure: (inout State) -> Void = { _ in }) {
		state.withLockUnchecked { state in
			state.files.addFolder("/home")
			configure(&state)
		}
	}

	/// The bytes of a public key, which start with its type. Without another seed, the key is the one that the server has.
	static func hostKey(ofType type: String, seed: UInt8 = 1) -> Data {
		return Data([0, 0, 0, UInt8(type.utf8.count)]) + Data(type.utf8) + Data(repeating: seed, count: 32)
	}

	static func credential(authentication: SFTPAuthentication = .password("secret"), basePath: CloudPath? = nil, hostKey: SFTPHostKey = SFTPHostKey(data: hostKey(ofType: "ssh-ed25519"))) -> SFTPCredential {
		return SFTPCredential(host: "example.com", username: "user", authentication: authentication, basePath: basePath, hostKey: hostKey)
	}

	// MARK: - Test Interface

	func withState<T>(_ body: (inout State) throws -> T) rethrows -> T {
		return try state.withLockUnchecked { try body(&$0) }
	}

	var files: SFTPFileSystemFake {
		return withState { $0.files }
	}

	/// The names of all requests, with the names of temporary files replaced by `TEMP`.
	var log: [String] {
		return withState { $0.log.map { SFTPServerFake.withoutTemporaryNames($0.name) } }
	}

	/// The names of the requests that the connection with the number carried, from 1 on, without the requests that a login consists of, even if they were sent later.
	func operationLog(ofConnection connection: Int) -> [String] {
		let loginNames: Set = ["connect", "handshake", "methods", "login password", "openChannel", "realpath .", "stat /home"]
		return withState { $0.log.filter { $0.connection == connection && !loginNames.contains($0.name) }.map { SFTPServerFake.withoutTemporaryNames($0.name) } }
	}

	/// The names of the requests on every connection after the one that carried a request with the prefix.
	func operationLog(afterConnectionWith prefix: String) -> [String] {
		let (connection, lastConnection) = withState { state in
			(state.log.last { $0.name.hasPrefix(prefix + " ") }?.connection ?? state.connectionCount, state.connectionCount)
		}
		return connection < lastConnection ? (connection + 1 ... lastConnection).flatMap(operationLog(ofConnection:)) : []
	}

	func log(startingWith prefix: String) -> [String] {
		return log.filter { $0.hasPrefix(prefix) }
	}

	var leaks: [String] {
		return withState { $0.leaks }
	}

	var promptAnswers: [[String]] {
		return withState { $0.promptAnswers }
	}

	var openConnectionCount: Int {
		return withState { $0.transports.count }
	}

	var connectionCount: Int {
		return withState { $0.connectionCount }
	}

	/// Returns once that many requests with the prefix have arrived since the last `clearLog()`.
	func waitForRequests(_ prefix: String, count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
		await waitUntil(sourceLocation: sourceLocation) { $0.log(startingWith: prefix).count >= count }
	}

	func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: (SFTPServerFake) -> Bool) async {
		let deadline = ContinuousClock.now + testWaitTimeout
		while !condition(self) {
			guard deadline > .now else {
				Issue.record("The server didn't get into the expected state: \(log)", sourceLocation: sourceLocation)
				return
			}
			try? await Task.sleep(for: .milliseconds(1))
		}
	}

	/// Ends the channels that are open now. libssh2 reports that only to the next request on each.
	func endOpenChannels() {
		withState { $0.channelEndCount += 1 }
	}

	func clearLog() {
		withState { $0.log = [] }
	}

	/// Makes the n-th of the following requests whose name starts with the prefix go wrong.
	func fail(_ prefix: String, occurrence: Int = 1, _ fault: SFTPFault) {
		withState { $0.faults.append((prefix, occurrence, fault)) }
	}

	func releaseHeldAnswers(to prefix: String = "") {
		let frames = withState { state in
			defer {
				state.heldFrames.removeAll { $0.name.hasPrefix(prefix) }
			}
			return state.heldFrames.filter { $0.name.hasPrefix(prefix) }
		}
		for (_, transport, frame) in frames {
			transport.deliver(frame)
		}
	}

	/// Sends requests that libssh2 answers on its own, and right after them the held answers.
	func releaseHeldAnswers(afterServerRequests count: Int) {
		let frames = withState { state in
			defer {
				state.heldFrames = []
			}
			return state.heldFrames
		}
		let requests = (0 ..< count).reduce(into: Data()) { data, _ in data += SFTPFrame.encode(SFTPFrame.serverRequestToken) }
		for (_, transport, frame) in frames {
			transport.deliver(requests + frame)
		}
	}

	var releasingAnswers: @Sendable () -> Void {
		return { self.releaseHeldAnswers() }
	}

	func holdWrites() {
		withState { $0.holdsWrites = true }
	}

	/// Whether a connection waits for its bytes to leave.
	var isHoldingAWrite: Bool {
		return withState { Array($0.transports.values) }.contains { $0.isHoldingAWrite }
	}

	func releaseWrites() {
		let transports = withState { state in
			state.holdsWrites = false
			return Array(state.transports.values)
		}
		for transport in transports {
			transport.releaseWrite()
		}
	}

	var floodedByteCount: Int {
		return withState { $0.floodedByteCount }
	}

	/// Sends bytes that nobody asked for.
	func sendBytes() {
		for transport in withState({ Array($0.transports.values) }) {
			transport.deliver(SFTPFrame.encode(0))
		}
	}

	/// Ends the current connections without any request.
	func cutConnections() {
		for transport in withState({ Array($0.transports.values) }) {
			transport.end(TCPConnectionError.closedByPeer)
		}
	}

	/// Runs what the server still has to do for ended connections.
	func finishLateActions() {
		withState { SFTPServerFake.runLateActions(&$0) }
	}

	func makeConnection(timing: SSHTiming = SSHTiming()) throws -> SSHConnection {
		return try SSHConnection(transport: SFTPTransportFake(server: self), timing: timing) { SSHSessionFake(server: self, socket: $0) }
	}

	func makeClient(credential: SFTPCredential = credential(), timing: SSHTiming = SSHTiming()) -> SFTPClient {
		return SFTPClient(credential: credential, timing: timing) { try self.makeConnection(timing: timing) }
	}

	func makeProvider(credential: SFTPCredential = credential(), maxPageSize: Int = .max, timing: SSHTiming = SSHTiming()) throws -> SFTPCloudProvider {
		return try SFTPCloudProvider(client: makeClient(credential: credential, timing: timing), maxPageSize: maxPageSize)
	}

	private static func withoutTemporaryNames(_ name: String) -> String {
		return name.replacing(#/\.cryptomator-upload-[0-9A-F-]{36}/#, with: "TEMP")
	}

	// MARK: - Network

	fileprivate func connect(_ transport: SFTPTransportFake, timeout: Duration) throws -> Int {
		return try withState { state in
			state.connectionCount += 1
			state.connectTimeout = timeout
			state.log.append(LogEntry(connection: state.connectionCount, name: "connect"))
			if !state.connectErrors.isEmpty {
				throw state.connectErrors.removeFirst()
			}
			if !state.delaysLateActions {
				SFTPServerFake.runLateActions(&state)
			}
			state.transports[state.connectionCount] = transport
			return state.connectionCount
		}
	}

	fileprivate func disconnect(_ connection: Int) {
		withState { $0.transports[connection] = nil }
	}

	/// The next bytes of the flood, or `nil` if there is none.
	fileprivate func takeFlood() -> Data? {
		return withState { state in
			guard let flood = state.flood else {
				return nil
			}
			let frame = SFTPFrame.encode(flood == .requests ? SFTPFrame.serverRequestToken : 0, length: 64 * 1024)
			state.floodedByteCount += frame.count
			return frame
		}
	}

	private static func runLateActions(_ state: inout State) {
		let actions = state.lateActions
		state.lateActions = []
		for action in actions {
			action(&state)
			state.didRun?(state.files)
		}
	}

	func register(_ request: SFTPRequest) -> Data {
		return withState { state in
			let token = state.nextToken
			state.nextToken += 1
			state.requests[token] = request
			return SFTPFrame.encode(token, length: request.length)
		}
	}

	func takeReply(_ token: UInt64) -> SFTPReply? {
		return withState { $0.replies.removeValue(forKey: token) }
	}

	func recordLeaks(_ leaks: [String]) {
		withState { $0.leaks += leaks }
	}

	func recordAnswers(_ answers: [String]) {
		withState { $0.promptAnswers.append(answers) }
	}

	/// Runs the requests in the bytes, up to one that ends the connection.
	fileprivate func receive(_ data: Data, from transport: SFTPTransportFake, connection: Int) {
		var decoder = SFTPFrame.Decoder()
		decoder.append(data)
		while let token = decoder.next() {
			let events = withState { SFTPServerFake.run(token, on: transport, connection: connection, &$0) }
			for event in events {
				switch event {
				case let .deliver(frame):
					transport.deliver(frame)
				case .end:
					transport.end(TCPConnectionError.closedByPeer)
					return
				}
			}
		}
	}

	private enum Event {
		case deliver(Data)
		case end
	}

	/// What the server sends for a request.
	private struct Delivery {
		/// What it sends before the answer.
		var events = [Event]()
		var isHeld = false
		var isClosing = false
	}

	private static func run(_ token: UInt64, on transport: SFTPTransportFake, connection: Int, _ state: inout State) -> [Event] {
		guard let request = state.requests.removeValue(forKey: token) else {
			return []
		}
		state.log.append(LogEntry(connection: connection, name: request.name))
		defer {
			state.didRun?(state.files)
		}
		var delivery = Delivery()
		for fault in takeFaults(for: request.name, &state) {
			if let ending = end(request, by: fault, &state) {
				return delivery.events + ending
			}
			if let reply = reply(to: request, with: fault, &state) {
				state.replies[token] = reply
				return delivery.events + [.deliver(SFTPFrame.encode(token))]
			}
			if case .silence = fault {
				return delivery.events
			}
			prepare(&delivery, for: fault, &state)
		}
		do {
			state.replies[token] = try request.action(&state)
		} catch let refusal as SFTPRefusal {
			state.replies[token] = .status(refusal.status)
		} catch {
			// OpenSSH ends the connection for a path with a NUL character.
			return [.end]
		}
		let frame = SFTPFrame.encode(token)
		if delivery.isHeld {
			state.heldFrames.append((request.name, transport, frame))
		} else {
			delivery.events.append(.deliver(frame))
		}
		return delivery.isClosing ? delivery.events + [.end] : delivery.events
	}

	/// Handles a fault after which the server still runs the request and answers it.
	private static func prepare(_ delivery: inout Delivery, for fault: SFTPFault, _ state: inout State) {
		switch fault {
		case .hold:
			delivery.isHeld = true
		case .closeAfterAnswer:
			delivery.isClosing = true
		case .changeHostKey:
			state.hostKeys = state.hostKeys.mapValues { $0.dropLast() + [99] }
			delivery.events.append(.deliver(SFTPFrame.encode(SFTPFrame.newHostKeyToken)))
		case let .reconfigure(change):
			change(&state)
		case let .otherClient(act):
			act(&state.files)
			state.didRun?(state.files)
		default:
			break
		}
	}

	private static func takeFaults(for name: String, _ state: inout State) -> [SFTPFault] {
		for index in state.faults.indices where name.hasPrefix(state.faults[index].prefix) {
			state.faults[index].occurrence -= 1
		}
		var faults = [SFTPFault]()
		while let index = state.faults.firstIndex(where: { $0.occurrence == 0 && name.hasPrefix($0.prefix) }) {
			faults.append(state.faults.remove(at: index).fault)
		}
		if faults.isEmpty, let fault = state.chooseFault?(name) {
			faults.append(fault)
		}
		return faults
	}

	/// Returns what happens if the fault ends the connection, and otherwise `nil`.
	private static func end(_ request: SFTPRequest, by fault: SFTPFault, _ state: inout State) -> [Event]? {
		switch fault {
		case .cutBefore:
			return [.end]
		case .cutAfter:
			_ = try? request.action(&state)
			return [.end]
		case .runAfterReconnect:
			state.lateActions.append { _ = try? request.action(&$0) }
			return [.end]
		case .cutInMiddleOfRename:
			if let paths = request.renamedPaths, (try? state.files.link(paths.source, to: paths.target)) != nil {
				state.lateActions.append { $0.files.finishRename(paths.source, to: paths.target) }
			}
			return [.end]
		case .disconnect:
			return [.deliver(SFTPFrame.encode(SFTPFrame.disconnectToken)), .end]
		default:
			return nil
		}
	}

	/// Returns the answer that the fault decides, and otherwise `nil`.
	private static func reply(to request: SFTPRequest, with fault: SFTPFault, _ state: inout State) -> SFTPReply? {
		switch fault {
		case let .refuse(status):
			return .status(status)
		case let .failAfter(code):
			_ = try? request.action(&state)
			return .code(code)
		case .endOfFile:
			return .endOfFile
		default:
			return nil
		}
	}
}

// MARK: - Handles

extension SFTPServerFake.State {
	/// The answer to a request, which stays available.
	func reply(_ token: UInt64) -> SFTPReply? {
		return replies[token]
	}

	mutating func openHandle(_ node: SFTPNodeFake, entries: [SFTPFolderEntry]? = nil) -> SFTPReply {
		let handle = Int(nextToken) + 1_000_000
		nextToken += 1
		handles[handle] = (node, entries)
		return .handle(handle)
	}

	func node(of handle: Int) throws -> SFTPNodeFake {
		guard let node = handles[handle]?.node else {
			throw SFTPRefusal.noSuchFile
		}
		return node
	}

	mutating func takeEntries(of handle: Int, count: Int) -> [SFTPFolderEntry] {
		let entries = handles[handle]?.entries ?? []
		handles[handle]?.entries = Array(entries.dropFirst(count))
		return Array(entries.prefix(count))
	}

	mutating func closeHandle(_ handle: Int) {
		handles[handle] = nil
	}

	/// The attributes that the server reports, which can lack some.
	func reported(_ attributes: SFTPAttributes) -> SFTPReply {
		return .attributes(SFTPAttributes(size: reportsSize ? attributes.size : nil, permissions: attributes.permissions, modificationTime: reportsDate ? attributes.modificationTime : nil))
	}
}

// MARK: - Transport

/// A header with a token and the length of what follows, which has no meaning.
enum SFTPFrame {
	static let disconnectToken = UInt64.max
	static let newHostKeyToken = UInt64.max - 1
	/// A request of the server, which libssh2 answers without a call for it.
	static let serverRequestToken = UInt64.max - 2
	private static let headerLength = 12

	static func encode(_ token: UInt64, length: Int = 0) -> Data {
		return withUnsafeBytes(of: token.bigEndian) { Data($0) } + withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) } + Data(count: length)
	}

	struct Decoder {
		private var bytes = Data()

		mutating func append(_ data: Data) {
			bytes.append(data)
		}

		/// Returns the token of the next complete frame.
		mutating func next() -> UInt64? {
			guard bytes.count >= headerLength else {
				return nil
			}
			let token = bytes.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
			let length = bytes.dropFirst(8).prefix(4).reduce(0) { $0 << 8 | Int($1) }
			guard bytes.count >= headerLength + length else {
				return nil
			}
			bytes = Data(bytes.dropFirst(headerLength + length))
			return token
		}
	}
}

final class SFTPTransportFake: TCPTransport {
	private struct State {
		var connection: Int?
		var bytes = Data()
		var ending: (any Error)?
		var reader: CheckedContinuation<Data, any Error>?
		var heldWriter: CheckedContinuation<Void, any Error>?
	}

	private let server: SFTPServerFake
	private let state = OSAllocatedUnfairLock(initialState: State())

	init(server: SFTPServerFake) {
		self.server = server
	}

	func connect(host: String, port: UInt16, timeout: Duration) async throws {
		let connection = try server.connect(self, timeout: timeout)
		state.withLock { $0.connection = connection }
	}

	func read(exactly count: Int) async throws -> Data {
		preconditionFailure("SFTP reads what has arrived")
	}

	func read(atMost count: Int) async throws -> Data {
		if let flood = server.takeFlood() {
			return flood
		}
		return try await withCheckedThrowingContinuation { continuation in
			let result = state.withLock { state -> Result<Data, any Error>? in
				if !state.bytes.isEmpty {
					defer {
						state.bytes = Data()
					}
					return .success(state.bytes)
				}
				if let ending = state.ending {
					return .failure(ending)
				}
				state.reader = continuation
				return nil
			}
			if let result {
				continuation.resume(with: result)
			}
		}
	}

	func write(_ data: Data) async throws {
		try await waitWhileWritesAreHeld()
		let connection = try state.withLock { state in
			if let ending = state.ending {
				throw ending
			}
			return state.connection
		}
		if let connection {
			server.receive(data, from: self, connection: connection)
		}
	}

	private func waitWhileWritesAreHeld() async throws {
		guard server.withState({ $0.holdsWrites }) else {
			return
		}
		try await withCheckedThrowingContinuation { continuation in
			let ending = state.withLock { state in
				if state.ending == nil {
					state.heldWriter = continuation
				}
				return state.ending
			}
			if let ending {
				continuation.resume(throwing: ending)
			} else if !server.withState({ $0.holdsWrites }) {
				// The writes were released right before the continuation was stored.
				releaseWrite()
			}
		}
	}

	var isHoldingAWrite: Bool {
		return state.withLock { $0.heldWriter != nil }
	}

	func releaseWrite() {
		let writer = state.withLock { state in
			defer {
				state.heldWriter = nil
			}
			return state.heldWriter
		}
		writer?.resume()
	}

	func close() {
		end(TCPConnectionError.unreachable(underlying: POSIXError(.ECANCELED)))
	}

	func deliver(_ data: Data) {
		let reader = state.withLock { state -> CheckedContinuation<Data, any Error>? in
			guard state.ending == nil else {
				return nil
			}
			guard let reader = state.reader else {
				state.bytes.append(data)
				return nil
			}
			state.reader = nil
			return reader
		}
		reader?.resume(returning: data)
	}

	func end(_ error: any Error) {
		let (connection, reader, writer) = state.withLock { state in
			state.ending = state.ending ?? error
			defer {
				state.reader = nil
				state.heldWriter = nil
			}
			return (state.connection, state.reader, state.heldWriter)
		}
		reader?.resume(throwing: error)
		writer?.resume(throwing: error)
		if let connection {
			server.disconnect(connection)
		}
	}
}
