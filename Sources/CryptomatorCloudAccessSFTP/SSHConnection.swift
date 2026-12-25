//
//  SSHConnection.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import CryptomatorCloudAccessCore
import Foundation
import os

/// The connection, or the channel of a request, ended before the answer arrived. If the request was sent, nobody knows whether the server ran it.
struct SSHConnectionLoss: Error {
	let error: any Error
}

/// The outcome of one attempt of a call to libssh2.
enum SSHCallResult<Value> {
	/// The call isn't finished, so it has to be repeated.
	case again
	case success(Value)
	/// The server refused the request.
	case status(UInt32)
	/// libssh2 failed with this code.
	case failure(Int32)
}

/// What an operation needs a channel for, which decides how long it may have to wait for one.
enum SFTPChannelUse {
	/// An upload or a download, which owns its channel for long. One channel always stays free of them, unless the server allows only one.
	case transfer
	/// Anything short: single requests, a listing, or the download of a small file.
	case request
}

/// The clock and the timer of a connection, which tests replace.
struct SSHTiming {
	/// Must go on while the process is suspended, so that a connection that died meanwhile is noticed.
	var now: @Sendable () -> ContinuousClock.Instant = { .now }
	var sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) }
}

/**
 One SSH connection with its SFTP channels. It connects once and isn't used again after it ended, so nothing that belongs to an old connection can reach a new one.

 libssh2 isn't thread-safe and any of its calls can take the answer to another call off the network. So every call runs in this actor and returns at once, and `drive()` repeats all unfinished calls until none of them gets any further. Only then does it wait for the network.
 */
actor SSHConnection {
	static let connectTimeout = Duration.seconds(10)
	static let loginTimeout = Duration.seconds(30)
	static let answerTimeout = Duration.seconds(60)
	static let checkTimeout = Duration.seconds(5)
	/// How long a connection may be silent before it is checked.
	static let trustedSilence = Duration.seconds(10)
	/// The app runs two uploads and two downloads at once, and one more channel serves everything else.
	static let maxChannelCount = 5
	/// While more bytes than this wait to be sent or to be taken by libssh2, the connection reads nothing. While more wait to be sent, it also starts no call. So a slow network or a slow reader doesn't fill the memory.
	static let maxBufferedByteCount = 1024 * 1024

	/// What `usability(at:)` needs to know without waiting for the actor.
	private struct Status {
		var hasEnded = false
		var isBusy = false
		var lastArrival: ContinuousClock.Instant
	}

	enum Usability {
		case usable
		/// Nothing has arrived for a while, so the connection may have died unnoticed.
		case needsCheck
		case ended
	}

	private let resources: SSHConnectionResources
	private let timing: SSHTiming
	private nonisolated let status: OSAllocatedUnfairLock<Status>
	/// The key that the server has to present, once it is known.
	private var expectedHostKey: Data?
	private(set) var basePath = [UInt8]()

	private var calls = [any SSHPendingCall]()
	private var isReading = false
	private var isWriting = false
	/// How many bytes were handed to the transport and how many of them it has sent.
	private var enqueuedByteCount = 0
	private var writtenByteCount = 0
	private var hasFailedToWrite = false
	private var lastWrite: ContinuousClock.Instant
	/// When the running login or check has to be finished.
	private var deadline: ContinuousClock.Instant?
	private var timer: (deadline: ContinuousClock.Instant, task: Task<Void, Never>)?
	private var ending: (any Error)?

	private var channelLimit = SSHConnection.maxChannelCount
	private var isOpeningChannel = false
	private var waiters = [ChannelWaiter]()
	private var nextChannelID = 0
	private var nextWaiterID = 0

	private struct ChannelWaiter {
		let id: Int
		let use: SFTPChannelUse
		let continuation: CheckedContinuation<Int, any Error>
	}

	init(transport: any TCPTransport, timing: SSHTiming = SSHTiming(), makeSession: @Sendable (SSHSocket) throws -> any SSHSession = { try LibSSH2Session(socket: $0) }) throws {
		let socket = SSHSocket()
		self.resources = try SSHConnectionResources(transport: transport, socket: socket, session: makeSession(socket))
		self.timing = timing
		self.lastWrite = timing.now()
		self.status = OSAllocatedUnfairLock(initialState: Status(lastArrival: timing.now()))
	}

	// MARK: - Login

	/// Connects to the server and returns the key that it presents. Nothing of a login has been sent then.
	func connect(host: String, port: UInt16, hostKey: SFTPHostKey?) async throws -> SFTPHostKey {
		expectedHostKey = hostKey?.data
		try await resources.transport.connect(host: host, port: port, timeout: SSHConnection.connectTimeout)
		deadline = timing.now() + SSHConnection.loginTimeout
		try await call { SSHCallResult($0.setPreferences(hostKeyMethods: SSHAlgorithms.hostKeyMethods(preferring: hostKey), ciphers: SSHAlgorithms.ciphers)) }
		do {
			let presentedKey = try await call { session -> SSHCallResult<Data> in
				let code = session.handshake()
				guard code == 0 else {
					return SSHCallResult(failure: code)
				}
				return session.hostKey().map { .success($0) } ?? .failure(LIBSSH2_ERROR_HOSTKEY_INIT)
			}
			expectedHostKey = presentedKey
			return SFTPHostKey(data: presentedKey)
		} catch SFTPError.protocolError(LIBSSH2_ERROR_KEX_FAILURE) {
			throw SFTPError.noCommonAlgorithm
		}
	}

	/// Signs in and looks up the base path. The caller closes the connection if this throws.
	func open(_ credential: SFTPCredential) async throws {
		_ = try await connect(host: credential.host, port: credential.port, hostKey: credential.hostKey)
		try await signIn(username: credential.username, authentication: credential.authentication)
		basePath = try await resolveBasePath(credential.basePath)
		deadline = nil
	}

	private func signIn(username: String, authentication: SFTPAuthentication) async throws {
		guard let methods = try await authenticationMethods(username: username) else {
			return
		}
		do {
			try await signIn(username: username, authentication: authentication, methods: methods)
		} catch CloudProviderError.unauthorized {
			// libssh2 reports a login that was accepted, but isn't enough, like a rejected one. Only after an accepted one does the server name other methods.
			guard try await !laterAuthenticationMethods(username: username).isSubset(of: methods) else {
				throw CloudProviderError.unauthorized
			}
			throw SFTPError.additionalAuthenticationRequired
		}
	}

	/// Returns the methods by which the user can sign in, or `nil` if the server needs no login. This request already names the user.
	private func authenticationMethods(username: String) async throws -> [String]? {
		return try await call { session in
			if let methods = session.authenticationMethods(username: username) {
				// The list can be empty.
				return .success(methods.split(separator: ",").map(String.init))
			}
			return session.isAuthenticated() ? .success(nil) : SSHCallResult(failure: session.lastError())
		}
	}

	/// Returns the methods after a rejected login, or none if the server doesn't tell, e.g., because it allows no further attempt.
	private func laterAuthenticationMethods(username: String) async throws -> Set<String> {
		do {
			return try await Set(authenticationMethods(username: username) ?? [])
		} catch SFTPError.hostKeyMismatch {
			throw SFTPError.hostKeyMismatch
		} catch {
			return []
		}
	}

	private func signIn(username: String, authentication: SFTPAuthentication, methods: [String]) async throws {
		switch authentication {
		case let .privateKey(privateKey, passphrase):
			try await signIn { $0.authenticate(username: username, privateKey: privateKey, passphrase: passphrase) }
		case let .password(password):
			let allowsPrompt = methods.contains("keyboard-interactive")
			if methods.contains("password") {
				do {
					return try await signIn { $0.authenticate(username: username, password: password) }
				} catch CloudProviderError.unauthorized where allowsPrompt {
					// The prompt can still accept it.
				}
			}
			guard allowsPrompt else {
				throw CloudProviderError.unauthorized
			}
			try await signInByPrompt(username: username, password: password)
		}
	}

	private func signInByPrompt(username: String, password: String) async throws {
		resources.socket.passwordPrompt = SSHPasswordPrompt(password: password)
		do {
			try await signIn { $0.authenticateByPrompt(username: username) }
		} catch let error where !(error is SSHConnectionLoss) && resources.socket.passwordPrompt.didMeetOtherQuestion {
			throw SFTPError.additionalAuthenticationRequired
		}
		if resources.socket.passwordPrompt.didMeetOtherQuestion {
			throw SFTPError.additionalAuthenticationRequired
		}
	}

	private func signIn(_ attempt: @escaping (any SSHSession) -> Int32) async throws {
		do {
			try await call { SSHCallResult(attempt($0)) }
		} catch let SFTPError.protocolError(code) {
			switch code {
			case LIBSSH2_ERROR_FILE, LIBSSH2_ERROR_KEYFILE_AUTH_FAILED:
				throw SFTPError.privateKeyUnreadable
			case LIBSSH2_ERROR_METHOD_NONE:
				throw SFTPError.noCommonAlgorithm
			case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, LIBSSH2_ERROR_PASSWORD_EXPIRED:
				throw CloudProviderError.unauthorized
			default:
				throw SFTPError.protocolError(code: code)
			}
		}
	}

	private func resolveBasePath(_ path: CloudPath?) async throws -> [UInt8] {
		return try await withChannel(for: .request) { channel in
			let resolvedPath: [UInt8]
			do {
				resolvedPath = try await channel.resolve(path.map { Array($0.path.utf8) } ?? Array(".".utf8))
			} catch SFTPError.status(SFTPStatus.noSuchFile) {
				throw SFTPError.basePathNotFound
			}
			try await channel.requireBasePath(resolvedPath)
			return resolvedPath
		}
	}

	// MARK: - State

	nonisolated func usability(at now: ContinuousClock.Instant) -> Usability {
		return status.withLock { status in
			if status.hasEnded {
				return .ended
			}
			return !status.isBusy && now - status.lastArrival > SSHConnection.trustedSilence ? .needsCheck : .usable
		}
	}

	/// Asks the server for the base path, so that a dead connection ends.
	func check() async throws {
		let basePath = basePath
		deadline = timing.now() + SSHConnection.checkTimeout
		startTimer()
		defer {
			deadline = nil
		}
		do {
			try await withChannel(for: .request) { channel in
				_ = try await channel.attributes(ofItemAt: basePath, followsLink: true)
			}
		} catch SFTPError.status {
			// Any answer shows that the server is there.
		}
	}

	/// Ends the connection without sending what is still queued.
	func close() {
		end(SSHConnectionLoss(error: TCPConnectionError.closedByPeer))
	}

	private func updateStatus() {
		let isBusy = !calls.isEmpty || resources.channels.values.contains { $0.isInUse }
		status.withLock { $0.isBusy = isBusy }
	}

	/**
	 Ends the connection and every call.

	 Bytes that arrived before the loss are still evaluated, so that an answer that the server sent right before it closed the connection counts.
	 */
	private func end(_ error: any Error) {
		guard ending == nil else {
			return
		}
		resources.transport.close()
		resources.socket.isLost = true
		if error is SSHConnectionLoss {
			finishAnsweredCalls(lossError: error)
		}
		guard ending == nil else {
			return
		}
		ending = error
		status.withLock { $0.hasEnded = true }
		for call in calls {
			call.fail(error)
		}
		calls = []
		for waiter in waiters {
			waiter.continuation.resume(throwing: error)
		}
		waiters = []
		timer?.task.cancel()
		timer = nil
		resources.free()
	}

	private func finishAnsweredCalls(lossError: any Error) {
		var isAdvancing = true
		while isAdvancing {
			isAdvancing = false
			for call in calls where call.startedAt != nil {
				guard let isAdvanced = attempt(call, loss: lossError) else {
					return
				}
				isAdvancing = isAdvancing || isAdvanced
			}
		}
	}

	/**
	 Calls libssh2 once and returns whether that got anything further. Returns `nil` if the server presented another key meanwhile, which ends the connection.

	 A key renewal replaces the key without comparing it. So the key is compared after every call, before the caller gets a result and before anything that the call wants to send leaves.
	 */
	private func attempt(_ call: any SSHPendingCall, loss: any Error) -> Bool? {
		let transferredByteCount = resources.socket.transferredByteCount
		let isFinished = call.attempt(resources.session, socket: resources.socket, loss: loss)
		if let expectedHostKey, resources.session.hasOtherHostKey(than: expectedHostKey) {
			end(SFTPError.hostKeyMismatch)
			return nil
		}
		if isFinished {
			call.finish()
			calls.removeAll { $0 === call }
		}
		return isFinished || resources.socket.transferredByteCount != transferredByteCount
	}

	// MARK: - Calls

	/**
	 Runs a call to libssh2 to its end, even if the task of the caller is cancelled.

	 - Parameter attempt: Calls libssh2 once, always with the same arguments.
	 - Throws: `SFTPError.status` or `SFTPError.protocolError` for a failed call, `SSHConnectionLoss` if the connection ended first, and `SFTPError.hostKeyMismatch` if the server presented another key.
	 */
	func call<Value: Sendable>(_ attempt: @escaping (any SSHSession) -> SSHCallResult<Value>) async throws -> Value {
		if let ending {
			throw ending
		}
		return try await withCheckedThrowingContinuation { continuation in
			calls.append(PendingCall(queuedAt: timing.now(), continuation: continuation, body: attempt))
			drive()
		}
	}

	private func drive() {
		guard ending == nil else {
			return
		}
		var isAdvancing = true
		while isAdvancing {
			isAdvancing = false
			for call in calls {
				if call.startedAt == nil {
					guard waitingByteCount <= SSHConnection.maxBufferedByteCount else {
						continue
					}
					call.startedAt = timing.now()
				}
				guard let isAdvanced = attempt(call, loss: SSHConnectionLoss(error: TCPConnectionError.closedByPeer)) else {
					return
				}
				if call.requestEnd == nil {
					call.requestEnd = enqueuedByteCount + resources.socket.outgoing.count
					call.requestSentAt = waitingByteCount == 0 ? call.startedAt : nil
				}
				isAdvancing = isAdvancing || isAdvanced
			}
		}
		if resources.socket.didReceiveDisconnect || resources.socket.hasFailed {
			end(SSHConnectionLoss(error: TCPConnectionError.closedByPeer))
			return
		}
		write()
		read()
		startTimer()
		updateStatus()
	}

	/// The bytes that libssh2 wants to send and that the transport hasn't sent yet.
	private var waitingByteCount: Int {
		return resources.socket.outgoing.count + enqueuedByteCount - writtenByteCount
	}

	private func write() {
		guard !isWriting, !resources.socket.outgoing.isEmpty else {
			return
		}
		isWriting = true
		let data = resources.socket.takeOutgoing()
		enqueuedByteCount += data.count
		Task { [weak self, transport = resources.transport] in
			do {
				try await transport.write(data)
				await self?.didWrite(data.count)
			} catch {
				await self?.didFailToWrite()
			}
		}
	}

	/// The failure ends the reading as well. The connection ends only then, because an answer can still be on its way.
	private func didFailToWrite() {
		hasFailedToWrite = true
		read()
	}

	private func didWrite(_ count: Int) {
		isWriting = false
		writtenByteCount += count
		lastWrite = timing.now()
		for call in calls {
			if call.requestSentAt == nil, let requestEnd = call.requestEnd, requestEnd <= writtenByteCount {
				call.requestSentAt = lastWrite
			}
		}
		drive()
	}

	/// Reads the next bytes, unless too many wait to be taken by libssh2 or to be sent. libssh2 answers some requests of the server on its own, so a server that sends them without reading the answers would fill the memory. The task doesn't keep the connection alive.
	private func read() {
		guard !isReading, resources.socket.receivedByteCount <= SSHConnection.maxBufferedByteCount, waitingByteCount <= SSHConnection.maxBufferedByteCount || hasFailedToWrite else {
			return
		}
		isReading = true
		Task { [weak self, transport = resources.transport] in
			do {
				let data = try await transport.read(atMost: 64 * 1024)
				await self?.didRead(data)
			} catch {
				await self?.end(SSHConnectionLoss(error: error))
			}
		}
	}

	private func didRead(_ data: Data) {
		isReading = false
		guard ending == nil else {
			return
		}
		resources.socket.didReceive(data)
		let now = timing.now()
		status.withLock { $0.lastArrival = now }
		drive()
	}

	// MARK: - Time Limits

	/// A call's time starts once its request was sent. Until then, the connection only has to send something.
	private func deadline(of call: any SSHPendingCall) -> ContinuousClock.Instant {
		return max(call.startedAt ?? call.queuedAt, call.requestSentAt ?? lastWrite) + SSHConnection.answerTimeout
	}

	private func nextDeadline() -> ContinuousClock.Instant? {
		return (calls.map(deadline(of:)) + [deadline].compactMap(\.self)).min()
	}

	private func startTimer() {
		guard let deadline = nextDeadline() else {
			return
		}
		if let timer, timer.deadline <= deadline {
			return
		}
		timer?.task.cancel()
		timer = (deadline, Task { [weak self, sleepUntil = timing.sleepUntil] in
			do {
				try await sleepUntil(deadline)
				await self?.timerDidFire()
			} catch {
				// The timer was replaced or the connection ended.
			}
		})
	}

	private func timerDidFire() {
		timer = nil
		guard ending == nil, let deadline = nextDeadline() else {
			return
		}
		if deadline <= timing.now() {
			end(SSHConnectionLoss(error: TCPConnectionError.timedOut))
		} else {
			startTimer()
		}
	}

	// MARK: - Channels

	/// Runs `body` with a channel that no other operation uses meanwhile. A channel that `body` leaves in the middle of something is given up.
	nonisolated func withChannel<T>(for use: SFTPChannelUse, _ body: (SFTPChannel) async throws -> T) async throws -> T {
		let id = try await acquireChannel(for: use)
		do {
			let value = try await body(SFTPChannel(connection: self, id: id))
			await releaseChannel(id)
			return value
		} catch {
			await releaseChannel(id)
			throw error
		}
	}

	/// Stops waiting at once if the task is cancelled, because a transfer can keep a channel for long.
	private func acquireChannel(for use: SFTPChannelUse) async throws -> Int {
		if let ending {
			throw ending
		}
		let id = nextWaiterID
		nextWaiterID += 1
		return try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { continuation in
				waiters.append(ChannelWaiter(id: id, use: use, continuation: continuation))
				serveWaiters()
			}
		} onCancel: {
			Task {
				await cancelWaiter(id)
			}
		}
	}

	private func cancelWaiter(_ id: Int) {
		guard let index = waiters.firstIndex(where: { $0.id == id }) else {
			return
		}
		waiters.remove(at: index).continuation.resume(throwing: CancellationError())
	}

	private func serveWaiters() {
		var remaining = [ChannelWaiter]()
		for waiter in waiters {
			if let id = freeChannel(for: waiter.use) {
				resources.channels[id]?.use = waiter.use
				waiter.continuation.resume(returning: id)
			} else {
				remaining.append(waiter)
			}
		}
		waiters = remaining
		if waiters.contains(where: { mayUseChannel($0.use, of: channelLimit) }), resources.channels.count < channelLimit, !isOpeningChannel {
			isOpeningChannel = true
			Task {
				await openChannel()
			}
		}
		updateStatus()
	}

	private func freeChannel(for use: SFTPChannelUse) -> Int? {
		guard mayUseChannel(use, of: resources.channels.values.count { !$0.isRetired }) else {
			return nil
		}
		return resources.channels.first { !$0.value.isInUse }?.key
	}

	/// A transfer waits until another channel is open besides its own, because only a refused opening shows how many the server allows. One transfer may always run.
	private func mayUseChannel(_ use: SFTPChannelUse, of channelCount: Int) -> Bool {
		return use == .request || resources.channels.values.count { $0.use == .transfer } < max(1, channelCount - 1)
	}

	/// Opens one channel at a time, because libssh2 keeps the state of an opening in the session.
	private func openChannel() async {
		let otherChannelCount = resources.channels.count
		do {
			let pointer = try await call { session in
				session.openSFTP().map { SSHCallResult.success($0) } ?? SSHCallResult(failure: session.lastError())
			}
			resources.channels[nextChannelID] = SSHConnectionResources.Channel(pointer: pointer)
			nextChannelID += 1
		} catch {
			if otherChannelCount == 0 {
				for waiter in waiters {
					waiter.continuation.resume(throwing: error)
				}
				waiters = []
				// A connection without any channel is of no use, so the next operation tries a new one.
				close()
			} else {
				// The server allows no more channels, so the connection works with as many as it had. Some of them can have been closed meanwhile.
				channelLimit = otherChannelCount
			}
		}
		isOpeningChannel = false
		serveWaiters()
	}

	private func releaseChannel(_ id: Int) {
		guard let channel = resources.channels[id] else {
			return
		}
		if channel.isBroken || !channel.handles.isEmpty {
			retire(id)
		} else {
			resources.channels[id]?.use = nil
		}
		serveWaiters()
	}

	private func retire(_ id: Int) {
		resources.channels[id]?.isRetired = true
		Task {
			await retireChannel(id)
		}
	}

	/**
	 Closes a channel that is given up. Its last request may have been sent only partly, so no other request may follow on it.

	 The end-of-file message comes first. After it, closing a handle sends nothing and only frees it. Shutting down the channel before would leak the handles.
	 */
	private func retireChannel(_ id: Int) async {
		guard let channel = resources.channels[id] else {
			return
		}
		_ = try? await call { SSHCallResult($0.sendEndOfFile(of: channel.pointer)) }
		for handle in channel.handles {
			try? await closeHandle(handle, ofChannel: id)
		}
		_ = try? await call { [resources] session in
			let result = SSHCallResult(session.shutDown(channel.pointer))
			if case .again = result {
				return result
			}
			resources.channels[id] = nil
			return result
		}
		serveWaiters()
	}

	/// Runs a call on a channel. After any failure but a status of the server, the channel isn't used again. If only the channel ended, the caller learns as little about its request as after the end of the connection, so it gets the same error.
	func call<Value: Sendable>(onChannel id: Int, _ attempt: @escaping (any SSHSession, SSHPointer) -> SSHCallResult<Value>) async throws -> Value {
		if let ending {
			throw ending
		}
		guard let pointer = resources.channels[id]?.pointer else {
			throw SFTPError.protocolError(code: LIBSSH2_ERROR_CHANNEL_UNKNOWN)
		}
		do {
			return try await call { attempt($0, pointer) }
		} catch let SFTPError.protocolError(code) {
			resources.channels[id]?.isBroken = true
			// Closing the handles of a channel that is given up always fails with one of the codes.
			guard code == LIBSSH2_ERROR_SOCKET_RECV || code == LIBSSH2_ERROR_SOCKET_SEND, resources.channels[id]?.isRetired != true else {
				throw SFTPError.protocolError(code: code)
			}
			retireFreeChannels()
			throw SSHConnectionLoss(error: TCPConnectionError.closedByPeer)
		}
	}

	/// Gives up all channels that no operation uses. A server that ends idle channels has probably ended them, too, and libssh2 shows that only to the next request.
	private func retireFreeChannels() {
		for (id, channel) in resources.channels where !channel.isInUse {
			retire(id)
		}
	}

	func openHandle(onChannel id: Int, _ open: @escaping (any SSHSession, SSHPointer) -> SSHPointer?) async throws -> SSHPointer {
		return try await call(onChannel: id) { [resources] session, sftp in
			guard let handle = open(session, sftp) else {
				return SSHCallResult(failure: session.lastError(), statusOf: sftp, in: session)
			}
			// Remembered at once, so that the handle is freed even if the connection ends before the caller goes on.
			resources.channels[id]?.handles.insert(handle)
			return .success(handle)
		}
	}

	/// Any result but "again" has freed the handle.
	func closeHandle(_ handle: SSHPointer, ofChannel id: Int) async throws {
		try await call(onChannel: id) { [resources] session, sftp in
			let result = SSHCallResult(session.closeHandle(handle), statusOf: sftp, in: session)
			if case .again = result {
				return result
			}
			resources.channels[id]?.handles.remove(handle)
			return result
		}
	}
}

/// Owns what has to be closed and freed with a connection, also if the connection is released while it is open.
final class SSHConnectionResources: @unchecked Sendable {
	// Only the connection's actor uses the properties, and `deinit` runs once nobody else does.

	struct Channel {
		let pointer: SSHPointer
		var handles = Set<SSHPointer>()
		var use: SFTPChannelUse?
		var isBroken = false
		var isRetired = false

		var isInUse: Bool {
			return use != nil || isRetired
		}
	}

	private static let maxFreeAttempts = 100

	let transport: any TCPTransport
	let socket: SSHSocket
	let session: any SSHSession
	var channels = [Int: Channel]()
	private var isFreed = false

	init(transport: any TCPTransport, socket: SSHSocket, session: any SSHSession) {
		self.transport = transport
		self.socket = socket
		self.session = session
	}

	deinit {
		transport.close()
		free()
	}

	/// Frees the handles, then the channels, then the session. The socket is lost by then, so no call waits for an answer.
	func free() {
		guard !isFreed else {
			return
		}
		isFreed = true
		socket.isLost = true
		for channel in channels.values {
			for handle in channel.handles {
				repeatCall("closeHandle") { session.closeHandle(handle) }
			}
			repeatCall("shutDown") { session.shutDown(channel.pointer) }
		}
		channels = [:]
		repeatCall("free") { session.free() }
	}

	private func repeatCall(_ name: String, _ call: () -> Int32) {
		for _ in 0 ..< SSHConnectionResources.maxFreeAttempts where call() != LIBSSH2_ERROR_EAGAIN {
			return
		}
		CloudAccessDDLogDebug("SSHConnection: gave up \(name), because libssh2 doesn't finish it")
	}
}

// MARK: - Pending Calls

/// A call of any result type that hasn't got its answer yet. Only the connection's actor uses it.
private protocol SSHPendingCall: AnyObject {
	var queuedAt: ContinuousClock.Instant { get }
	/// When libssh2 was called first, or `nil` if the call still waits for that.
	var startedAt: ContinuousClock.Instant? { get set }
	/// The position in all sent bytes at which the call's request ends.
	var requestEnd: Int? { get set }
	var requestSentAt: ContinuousClock.Instant? { get set }

	/// Calls libssh2 once and returns whether the call has a result now, which the caller gets from `finish()`.
	func attempt(_ session: any SSHSession, socket: SSHSocket, loss: any Error) -> Bool
	func finish()
	func fail(_ error: any Error)
}

private final class PendingCall<Value: Sendable>: SSHPendingCall {
	let queuedAt: ContinuousClock.Instant
	var startedAt: ContinuousClock.Instant?
	var requestEnd: Int?
	var requestSentAt: ContinuousClock.Instant?
	private var result: Result<Value, any Error>?
	private let continuation: CheckedContinuation<Value, any Error>
	private let body: (any SSHSession) -> SSHCallResult<Value>

	init(queuedAt: ContinuousClock.Instant, continuation: CheckedContinuation<Value, any Error>, body: @escaping (any SSHSession) -> SSHCallResult<Value>) {
		self.queuedAt = queuedAt
		self.continuation = continuation
		self.body = body
	}

	func attempt(_ session: any SSHSession, socket: SSHSocket, loss: any Error) -> Bool {
		switch body(session) {
		case .again:
			return false
		case let .success(value):
			result = .success(value)
		case let .status(status):
			result = .failure(SFTPError.status(status))
		case let .failure(code):
			if code.endsConnection {
				socket.hasFailed = true
			}
			// libssh2 uses the same codes for an answer of the server and for a lost one.
			let isLost = socket.didReportLoss || socket.didReceiveDisconnect || socket.hasFailed
			result = .failure(isLost ? loss : SFTPError.protocolError(code: code))
		}
		return true
	}

	func finish() {
		guard let result else {
			return
		}
		continuation.resume(with: result)
	}

	func fail(_ error: any Error) {
		continuation.resume(throwing: error)
	}
}

extension SSHCallResult {
	/// The result of a call that returned the code instead of a value. It has to be repeated after `LIBSSH2_ERROR_EAGAIN`.
	init(failure code: Int32) {
		self = code == LIBSSH2_ERROR_EAGAIN ? .again : .failure(code)
	}

	init(failure code: Int32, statusOf sftp: SSHPointer, in session: any SSHSession) {
		let status = code == LIBSSH2_ERROR_SFTP_PROTOCOL ? session.lastStatus(of: sftp) : 0
		self = status == 0 ? SSHCallResult(failure: code) : .status(status)
	}

	/// The result of a request that returned the code and, unless that is negative, a value.
	init(_ code: Int32, statusOf sftp: SSHPointer, in session: any SSHSession, value: @autoclosure () -> Value) {
		self = code < 0 ? SSHCallResult(failure: code, statusOf: sftp, in: session) : .success(value())
	}
}

extension SSHCallResult<Void> {
	init(_ code: Int32) {
		self = code < 0 ? SSHCallResult(failure: code) : .success(())
	}

	init(_ code: Int32, statusOf sftp: SSHPointer, in session: any SSHSession) {
		self.init(code, statusOf: sftp, in: session, value: ())
	}
}

private extension Int32 {
	/// Whether libssh2's error says that the whole connection can't go on, not only the call or its channel. `LIBSSH2_ERROR_SOCKET_RECV` and `LIBSSH2_ERROR_SOCKET_SEND` don't, because libssh2 also fails with them if only the channel ended.
	var endsConnection: Bool {
		switch self {
		case LIBSSH2_ERROR_SOCKET_DISCONNECT, LIBSSH2_ERROR_INVALID_MAC, LIBSSH2_ERROR_MAC_FAILURE, LIBSSH2_ERROR_DECRYPT, LIBSSH2_ERROR_ENCRYPT:
			return true
		default:
			return false
		}
	}
}
