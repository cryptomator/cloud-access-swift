//
//  SSHSessionFake.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import CryptomatorCloudAccessCore
import Foundation
import Testing
@testable import CryptomatorCloudAccessSFTP

/**
 Behaves like libssh2 towards the connection: it never waits, keeps the state of an unfinished call until the call is repeated, and takes every arrived answer off the network, whichever call it belongs to.

 It also checks the rules that libssh2 can't check: no call after `free()`, and no other request on a channel in the middle of a transfer or while a call for a request on it is unfinished.
 */
final class SSHSessionFake: SSHSession {
	private struct Channel {
		/// The server's `channelEndCount` when the channel was opened.
		let endCount: Int
		var hasSentEndOfFile = false
	}

	private struct Handle {
		let channel: Int
		let path: String
		/// The writes that aren't confirmed yet.
		var writes = [(token: UInt64, count: Int)]()
		var offset = 0
		var entries = [SFTPFolderEntry]()
	}

	private static let maxWriteLength = 32000

	private let server: SFTPServerFake
	private let socket: SSHSocket
	private var decoder = SFTPFrame.Decoder()
	private var arrivedTokens = Set<UInt64>()
	private var pendingRequests = [String: (token: UInt64, channel: Int?)]()
	private var channels = [Int: Channel]()
	private var handles = [Int: Handle]()
	private var nextChannel = 1
	private var errorCode: Int32 = 0
	private var statuses = [Int: UInt32]()
	private var presentedHostKey: Data?
	private var hostKeyTypes = [String]()
	private var isAccepted = false
	private var isFreed = false

	init(server: SFTPServerFake, socket: SSHSocket) {
		self.server = server
		self.socket = socket
	}

	// MARK: - Answers

	private func send(_ request: SFTPRequest) -> UInt64? {
		let frame = server.register(request)
		guard frame.withUnsafeBytes({ socket.send($0) }) >= 0 else {
			errorCode = LIBSSH2_ERROR_SOCKET_SEND
			return nil
		}
		return frame.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
	}

	/// Takes the arrived bytes, at most as many as the server allows per attempt. Returns `false` once the connection is lost.
	private func receive() -> Bool {
		if isFreed {
			Issue.record("libssh2 was called after its session was freed")
		}
		var remaining = server.withState { $0.bytesPerAttempt }
		while remaining > 0 {
			var buffer = [UInt8](repeating: 0, count: min(remaining, 4096))
			let count = buffer.withUnsafeMutableBytes { socket.receive(into: $0) }
			if count == -Int(EAGAIN) {
				break
			}
			guard count > 0 else {
				errorCode = LIBSSH2_ERROR_SOCKET_RECV
				return false
			}
			remaining -= count
			decoder.append(Data(buffer.prefix(count)))
		}
		while let token = decoder.next() {
			switch token {
			case SFTPFrame.disconnectToken:
				socket.didReceiveDisconnect = true
				errorCode = LIBSSH2_ERROR_SOCKET_DISCONNECT
				return false
			case SFTPFrame.newHostKeyToken:
				presentedHostKey = server.withState { $0.hostKeys.values.first }
			case SFTPFrame.serverRequestToken:
				_ = SFTPFrame.encode(0, length: 64 * 1024).withUnsafeBytes { socket.send($0) }
			default:
				arrivedTokens.insert(token)
			}
		}
		return true
	}

	/// Sends the request on the first call with the key and returns its answer once it has arrived. Otherwise it returns `nil` and sets the error.
	private func reply(_ key: String, _ request: @autoclosure () -> SFTPRequest) -> SFTPReply? {
		if pendingRequests[key] == nil {
			let request = request()
			if let endCount = request.channel.flatMap({ channels[$0]?.endCount }), server.withState({ $0.channelEndCount > endCount }), !["endOfFile", "closeChannel"].contains(request.name) {
				return .code(LIBSSH2_ERROR_SOCKET_RECV)
			}
			guard let token = send(request) else {
				return nil
			}
			pendingRequests[key] = (token, request.channel)
		}
		guard let token = pendingRequests[key]?.token else {
			return nil
		}
		let isConnected = receive()
		guard arrivedTokens.remove(token) != nil else {
			if isConnected {
				errorCode = LIBSSH2_ERROR_EAGAIN
			} else {
				pendingRequests[key] = nil
			}
			return nil
		}
		pendingRequests[key] = nil
		return server.takeReply(token)
	}

	/// The result of a request whose answer holds nothing else.
	private func code(of reply: SFTPReply?, on channel: Int? = nil) -> Int32 {
		switch reply {
		case nil:
			return errorCode
		case let .status(status):
			if let channel {
				statuses[channel] = status
			}
			errorCode = LIBSSH2_ERROR_SFTP_PROTOCOL
		case let .code(code):
			errorCode = code
		default:
			errorCode = 0
		}
		return errorCode
	}

	private func request(_ name: String, on sftp: SSHPointer? = nil, length: Int = 0, _ action: @escaping SFTPRequest.Action) -> SFTPRequest {
		if let sftp {
			checkChannel(sftp.bitPattern, for: name)
		}
		return SFTPRequest(name: name, channel: sftp?.bitPattern, length: length, action: action)
	}

	/// libssh2 would put another request into the middle of a partly sent one, so a channel with unconfirmed writes takes nothing else.
	private func checkChannel(_ channel: Int, for name: String) {
		guard !socket.isLost else {
			return
		}
		if channels[channel] == nil {
			Issue.record("\(name) was sent on a closed channel")
		}
		if let pending = pendingRequests.first(where: { $0.value.channel == channel }) {
			Issue.record("\(name) was sent on a channel before \(pending.key) was finished")
		}
		if handles.values.contains(where: { $0.channel == channel && !$0.writes.isEmpty }), !name.hasPrefix("write "), name != "endOfFile" {
			Issue.record("\(name) was sent on a channel with unconfirmed writes")
		}
	}

	private func text(_ path: [UInt8]) -> String {
		return SFTPFileSystemFake.text(path)
	}

	// MARK: - Session

	func setPreferences(hostKeyMethods: String, ciphers: String) -> Int32 {
		hostKeyTypes = hostKeyMethods.components(separatedBy: ",").map { $0.hasPrefix("rsa-") ? "ssh-rsa" : $0 }
		return 0
	}

	func handshake() -> Int32 {
		let types = hostKeyTypes
		let reply = reply("handshake", request("handshake") { state in
			guard !state.isOutdated, let key = types.compactMap({ state.hostKeys[$0] }).first else {
				return .code(LIBSSH2_ERROR_KEX_FAILURE)
			}
			return .hostKey(key)
		})
		if case let .hostKey(key) = reply {
			presentedHostKey = key
		}
		return code(of: reply)
	}

	func lastError() -> Int32 {
		return errorCode
	}

	func hostKey() -> Data? {
		return presentedHostKey
	}

	func hasOtherHostKey(than key: Data) -> Bool {
		return presentedHostKey.map { $0 != key } ?? false
	}

	func authenticationMethods(username: String) -> String? {
		let reply = reply("methods", request("methods") { .methods($0.methods) })
		guard case let .methods(methods) = reply else {
			_ = code(of: reply)
			return nil
		}
		errorCode = 0
		isAccepted = methods == nil
		return methods
	}

	func isAuthenticated() -> Bool {
		return isAccepted
	}

	func authenticate(username: String, password: String) -> Int32 {
		return code(of: reply("password", request("login password") { SSHSessionFake.answer(isAccepted: $0.acceptsPasswordMethod && $0.password == password, LIBSSH2_ERROR_AUTHENTICATION_FAILED, &$0) }))
	}

	/// libssh2 fails with the same code if the login is rejected and if the server wants a second factor.
	private static func answer(isAccepted: Bool, _ code: Int32, _ state: inout SFTPServerFake.State) -> SFTPReply {
		guard isAccepted else {
			state.methods = state.methodsAfterRejection ?? state.methods
			return .code(code)
		}
		if let secondFactorMethods = state.secondFactorMethods {
			state.methods = secondFactorMethods
			return .code(code)
		}
		return .done
	}

	/// The text of the key names what happens: `valid`, `unknown`, `unreadable` or `outdated`.
	func authenticate(username: String, privateKey: String, passphrase: String?) -> Int32 {
		switch privateKey {
		case "unreadable":
			return LIBSSH2_ERROR_FILE
		case "outdated":
			return LIBSSH2_ERROR_METHOD_NONE
		default:
			return code(of: reply("key", request("login key") { SSHSessionFake.answer(isAccepted: privateKey == "valid", LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, &$0) }))
		}
	}

	func authenticateByPrompt(username: String) -> Int32 {
		while true {
			let reply = reply("prompt", request("login prompt") { state in
				guard !state.promptRounds.isEmpty else {
					return SSHSessionFake.answer(isAccepted: state.promptAnswers.joined().contains(state.password), LIBSSH2_ERROR_AUTHENTICATION_FAILED, &state)
				}
				return .questions(state.promptRounds.removeFirst())
			})
			guard case let .questions(questions) = reply else {
				return code(of: reply)
			}
			server.recordAnswers(socket.passwordPrompt.answers(toQuestionsWithEcho: questions))
		}
	}

	func free() -> Int32 {
		if !handles.isEmpty {
			server.recordLeaks(handles.values.map { "handle of \($0.path)" })
		}
		isFreed = true
		return 0
	}

	// MARK: - Channels

	func openSFTP() -> SSHPointer? {
		let channelCount = channels.count
		let reply = reply("openChannel", request("openChannel") { channelCount < $0.maxChannelCount ? .done : .code(LIBSSH2_ERROR_CHANNEL_FAILURE) })
		guard code(of: reply) == 0 else {
			return nil
		}
		defer {
			nextChannel += 1
		}
		channels[nextChannel] = Channel(endCount: server.withState { $0.channelEndCount })
		return SSHPointer(bitPattern: nextChannel)
	}

	func lastStatus(of sftp: SSHPointer) -> UInt32 {
		return statuses[sftp.bitPattern] ?? 0
	}

	func sendEndOfFile(of sftp: SSHPointer) -> Int32 {
		let code = code(of: reply("endOfFile \(sftp.bitPattern)", request("endOfFile", on: sftp) { _ in .done }))
		if code == 0 {
			channels[sftp.bitPattern]?.hasSentEndOfFile = true
		}
		return code
	}

	func shutDown(_ sftp: SSHPointer) -> Int32 {
		let channel = sftp.bitPattern
		if handles.values.contains(where: { $0.channel == channel }) {
			server.recordLeaks(handles.values.filter { $0.channel == channel }.map { "handle of \($0.path)" })
		}
		let code = code(of: reply("closeChannel \(channel)", request("closeChannel", on: sftp) { _ in .done }))
		if code != LIBSSH2_ERROR_EAGAIN {
			channels[channel] = nil
		}
		return code
	}

	// MARK: - Handles

	func openFile(at path: [UInt8], flags: UInt, permissions: Int, on sftp: SSHPointer) -> SSHPointer? {
		let creates = flags & UInt(LIBSSH2_FXF_CREAT) != 0
		return open(path, on: sftp, name: creates ? "create" : "open") { state in
			try checkNul(path)
			let node = try creates ? state.files.create(.file(Data()), at: path, permissions: UInt32(permissions) & 0o755) : state.files.node(at: path, followsLink: true)
			return state.openHandle(node)
		}
	}

	func openFolder(at path: [UInt8], on sftp: SSHPointer) -> SSHPointer? {
		return open(path, on: sftp, name: "openFolder") { state in
			try checkNul(path)
			let resolvedPath = try state.files.resolve(path, followsLast: true)
			let node = try state.files.node(at: path, followsLink: true)
			guard node.isFolder else {
				throw SFTPRefusal.noSuchFile
			}
			return state.openHandle(node, entries: state.files.entries(ofFolderAt: resolvedPath))
		}
	}

	private func open(_ path: [UInt8], on sftp: SSHPointer, name: String, _ action: @escaping SFTPRequest.Action) -> SSHPointer? {
		let name = "\(name) \(text(path))"
		let reply = reply("\(sftp.bitPattern) \(name)", request(name, on: sftp, action))
		guard case let .handle(handle) = reply else {
			_ = code(of: reply, on: sftp.bitPattern)
			return nil
		}
		handles[handle] = Handle(channel: sftp.bitPattern, path: text(path))
		return SSHPointer(bitPattern: handle)
	}

	private func sftp(of handle: SSHPointer) -> SSHPointer {
		return SSHPointer(bitPattern: handles[handle.bitPattern]?.channel ?? 0)
	}

	private func path(of handle: SSHPointer) -> String {
		return handles[handle.bitPattern]?.path ?? "?"
	}

	private func handleReply(_ name: String, _ handle: SSHPointer, _ action: @escaping SFTPRequest.Action) -> SFTPReply? {
		return reply("\(name) \(handle.bitPattern)", request("\(name) \(path(of: handle))", on: sftp(of: handle), action))
	}

	func closeHandle(_ handle: SSHPointer) -> Int32 {
		guard let channel = handles[handle.bitPattern]?.channel else {
			Issue.record("A handle was closed twice")
			return LIBSSH2_ERROR_BAD_USE
		}
		// On an ended channel, closing sends nothing and only frees the handle.
		guard channels[channel]?.hasSentEndOfFile != true else {
			handles[handle.bitPattern] = nil
			return LIBSSH2_ERROR_SOCKET_SEND
		}
		let code = code(of: handleReply("close", handle) { state in
			state.closeHandle(handle.bitPattern)
			return .done
		}, on: channel)
		if code != LIBSSH2_ERROR_EAGAIN {
			handles[handle.bitPattern] = nil
		}
		return code
	}

	func read(from handle: SSHPointer, into buffer: UnsafeMutableRawBufferPointer) -> Int {
		let offset = handles[handle.bitPattern]?.offset ?? 0
		let maxCount = min(buffer.count, SSHSessionFake.maxWriteLength)
		let channel = sftp(of: handle).bitPattern
		let reply = handleReply("read", handle) { state in
			guard let data = try state.node(of: handle.bitPattern).data else {
				throw SFTPRefusal.failure
			}
			let part = data.dropFirst(offset).prefix(maxCount)
			return part.isEmpty ? .endOfFile : .data(Data(part))
		}
		switch reply {
		case .endOfFile:
			return 0
		case let .data(data):
			data.copyBytes(to: buffer)
			handles[handle.bitPattern]?.offset += data.count
			return data.count
		default:
			return Int(code(of: reply, on: channel))
		}
	}

	func write(_ bytes: UnsafeRawBufferPointer, to handle: SSHPointer) -> Int {
		guard var state = handles[handle.bitPattern] else {
			return Int(LIBSSH2_ERROR_BAD_USE)
		}
		defer {
			handles[handle.bitPattern] = state
		}
		// The caller passes the unconfirmed bytes again, of which the first ones are on their way.
		var sentCount = state.writes.reduce(0) { $0 + $1.count }
		while sentCount < bytes.count {
			let data = Data(bytes[sentCount ..< min(bytes.count, sentCount + SSHSessionFake.maxWriteLength)])
			let offset = state.offset
			guard let token = send(SFTPRequest(name: "write \(state.path)", channel: state.channel, length: data.count, action: { server in
				try server.files.write(data, at: offset, to: server.node(of: handle.bitPattern))
				return .done
			})) else {
				return Int(errorCode)
			}
			state.writes.append((token, data.count))
			state.offset += data.count
			sentCount += data.count
		}
		let isConnected = receive()
		var confirmedCount = 0
		while let write = state.writes.first, arrivedTokens.contains(write.token) {
			if confirmedCount > 0, case .status = server.withState({ $0.reply(write.token) }) {
				break
			}
			arrivedTokens.remove(write.token)
			state.writes.removeFirst()
			let code = code(of: server.takeReply(write.token), on: state.channel)
			guard code == 0 else {
				return Int(code)
			}
			confirmedCount += write.count
		}
		if confirmedCount == 0 {
			errorCode = isConnected ? LIBSSH2_ERROR_EAGAIN : LIBSSH2_ERROR_SOCKET_RECV
			return Int(errorCode)
		}
		return confirmedCount
	}

	func synchronize(_ handle: SSHPointer) -> Int32 {
		let channel = sftp(of: handle).bitPattern
		return code(of: handleReply("synchronize", handle) { $0.synchronizeStatus == 0 ? .done : .status($0.synchronizeStatus) }, on: channel)
	}

	func attributes(ofHandle handle: SSHPointer, _ attributes: inout SFTPAttributes) -> Int32 {
		let channel = sftp(of: handle).bitPattern
		return attributesCode(of: handleReply("attributes", handle) { try $0.reported($0.node(of: handle.bitPattern).attributes) }, on: channel, &attributes)
	}

	func setPermissions(_ permissions: UInt32, ofHandle handle: SSHPointer) -> Int32 {
		let channel = sftp(of: handle).bitPattern
		return code(of: handleReply("setPermissions", handle) { state in
			try state.node(of: handle.bitPattern).permissions = permissions
			return .done
		}, on: channel)
	}

	func readFolder(_ handle: SSHPointer, name: UnsafeMutableRawBufferPointer, _ attributes: inout SFTPAttributes?) -> Int32 {
		if handles[handle.bitPattern]?.entries.isEmpty == true {
			let channel = sftp(of: handle).bitPattern
			let reply = handleReply("readFolder", handle) { .entries($0.takeEntries(of: handle.bitPattern, count: 4)) }
			guard case let .entries(entries) = reply else {
				return code(of: reply, on: channel)
			}
			handles[handle.bitPattern]?.entries = entries
		}
		guard let entry = handles[handle.bitPattern]?.entries.first else {
			attributes = nil
			return 0
		}
		handles[handle.bitPattern]?.entries.removeFirst()
		name.copyBytes(from: entry.name)
		attributes = entry.attributes
		return Int32(entry.name.count)
	}

	// MARK: - Items

	private func itemReply(_ name: String, _ paths: [[UInt8]], on sftp: SSHPointer, _ action: @escaping SFTPRequest.Action) -> SFTPReply? {
		let name = ([name] + paths.map(text)).joined(separator: " ")
		return reply("\(sftp.bitPattern) \(name)", request(name, on: sftp) { state in
			for path in paths {
				try checkNul(path)
			}
			return try action(&state)
		})
	}

	private func attributesCode(of reply: SFTPReply?, on channel: Int, _ attributes: inout SFTPAttributes) -> Int32 {
		if case let .attributes(value) = reply {
			attributes = value
		}
		return code(of: reply, on: channel)
	}

	func attributes(ofItemAt path: [UInt8], followsLink: Bool, _ attributes: inout SFTPAttributes, on sftp: SSHPointer) -> Int32 {
		return attributesCode(of: itemReply(followsLink ? "stat" : "lstat", [path], on: sftp) { try $0.reported($0.files.node(at: path, followsLink: followsLink).attributes) }, on: sftp.bitPattern, &attributes)
	}

	func resolve(_ path: [UInt8], into resolvedPath: UnsafeMutableRawBufferPointer, on sftp: SSHPointer) -> Int32 {
		let reply = itemReply("realpath", [path], on: sftp) { state in
			let absolutePath = path.first == UInt8(ascii: "/") ? path : Array("/home/".utf8) + path.filter { $0 != UInt8(ascii: ".") }
			// Like OpenSSH, it accepts that the last component is missing.
			return try .path(state.files.resolve(absolutePath, followsLast: true))
		}
		guard case let .path(result) = reply else {
			return code(of: reply, on: sftp.bitPattern)
		}
		resolvedPath.copyBytes(from: result)
		return Int32(result.count)
	}

	func freeSpace(at path: [UInt8], _ bytes: inout UInt64, on sftp: SSHPointer) -> Int32 {
		let reply = itemReply("freeSpace", [path], on: sftp) { .byteCount($0.files.isFull ? 0 : 1_000_000) }
		if case let .byteCount(value) = reply {
			bytes = value
		}
		return code(of: reply, on: sftp.bitPattern)
	}

	func createFolder(at path: [UInt8], permissions: Int, on sftp: SSHPointer) -> Int32 {
		return code(of: itemReply("createFolder", [path], on: sftp) { state in
			_ = try state.files.create(.folder, at: path, permissions: UInt32(permissions) & 0o755)
			return .done
		}, on: sftp.bitPattern)
	}

	func removeFile(at path: [UInt8], on sftp: SSHPointer) -> Int32 {
		return code(of: itemReply("removeFile", [path], on: sftp) { state in
			try state.files.removeFile(at: path)
			return .done
		}, on: sftp.bitPattern)
	}

	func removeFolder(at path: [UInt8], on sftp: SSHPointer) -> Int32 {
		return code(of: itemReply("removeFolder", [path], on: sftp) { state in
			try state.files.removeFolder(at: path)
			return .done
		}, on: sftp.bitPattern)
	}

	func rename(_ source: [UInt8], to target: [UInt8], on sftp: SSHPointer) -> Int32 {
		let name = "rename \(text(source)) \(text(target))"
		func makeRequest() -> SFTPRequest {
			var request = request(name, on: sftp) { state in
				try state.files.rename(source, to: target)
				return .done
			}
			request.renamedPaths = (source, target)
			return request
		}
		return code(of: reply("\(sftp.bitPattern) \(name)", makeRequest()), on: sftp.bitPattern)
	}

	func replace(_ target: [UInt8], with source: [UInt8], on sftp: SSHPointer) -> Int32 {
		guard server.withState({ $0.supportsReplace }) else {
			statuses[sftp.bitPattern] = UInt32(LIBSSH2_FX_OP_UNSUPPORTED)
			errorCode = LIBSSH2_ERROR_SFTP_PROTOCOL
			return errorCode
		}
		return code(of: itemReply("replace", [source, target], on: sftp) { state in
			try state.files.replace(target, with: source)
			return .done
		}, on: sftp.bitPattern)
	}
}

private struct NulInPath: Error {}

/// OpenSSH ends the connection for a path with a NUL character.
private func checkNul(_ path: [UInt8]) throws {
	if path.contains(0) {
		throw NulInPath()
	}
}
