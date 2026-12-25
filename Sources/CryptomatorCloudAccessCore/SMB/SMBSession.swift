//
//  SMBSession.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

/// What a connection needs to sign in to a server.
struct SMBAccount: Sendable {
	let host: String
	let port: UInt16
	let username: String
	let password: String
	let domain: String?
}

/// A share of a server, or the pipe that lists the shares, along with the access to it.
struct SMBShareAddress: Sendable {
	enum ShareType: UInt8 {
		case disk = 1
		case pipe = 2
	}

	let account: SMBAccount
	let name: String
	var type = ShareType.disk
}

/// The clock that decides when a connection is dead. It goes on while the device or the process is suspended.
struct SMBTiming: Sendable {
	var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
	var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// The connection ended before a request was answered. It is `CloudProviderError.noInternetConnection` for the callers of the library.
struct SMBConnectionLostError: Error {
	let underlyingError: any Error
	/// Whether the time limit of the login or of a request ended the connection, so that trying again at once could take as long again. It is `false` if the server couldn't be reached in time, or if it didn't answer the check of a silent connection.
	let isTimeLimit: Bool
	/// Whether the server may have received the request.
	let wasSent: Bool
	let phase: Phase

	enum Phase {
		case connecting
		/// The server hadn't answered the first message. One that speaks only SMB 1 ends the connection instead.
		case negotiating
		case signingIn
		/// The connection could take the requests of the callers.
		case ready
	}
}

/// The server refused the negotiation, the login or the share. It isn't `SMBError.status`, because a new connection can sign in during an operation, which would take that error for the answer about its item.
struct SMBSetupError: Error {
	enum Step {
		/// The negotiation or the login, but not because of the username or password.
		case signIn
		case share
	}

	let step: Step
	let status: SMBStatus

	/// The error for the callers of the library.
	var publicError: SMBError {
		return .status(status.rawValue)
	}
}

struct SMBReply {
	let header: SMBHeader
	let message: Data
}

/**
 One connection to a server, with one login and one share. It never reconnects. After it ended, every request throws.

 All messages of the server arrive through one reader, which hands each reply to the request that waits for it. The reader and the watchdog don't keep the session alive, so releasing the session closes its connection.
 */
actor SMBSession {
	/// The identity of a server, by which the recovery of an upload or a move notices that the new connection reached another one.
	struct ServerIdentity: Equatable {
		let guid: UUID
		let dialect: SMBDialect
	}

	private enum EndReason {
		case lost(any Error, isTimeLimit: Bool)
		/// The server broke the protocol or the protection of the messages. Every request that waits for a reply or uses this session afterwards throws the error, so that an attack isn't reported as a lost connection.
		case violation(any Error)
	}

	private struct PendingRequest {
		let command: SMBCommand
		let maxOutputLength: Int
		let isEncrypted: Bool
		let isNegotiationCheck: Bool
		let sentAt: ContinuousClock.Instant
		var result: Result<SMBReply, any Error>?
		var continuation: CheckedContinuation<SMBReply, any Error>?
	}

	private struct CreditWaiter {
		let id: UUID
		let charge: Int
		let continuation: CheckedContinuation<Void, any Error>
	}

	private static let connectTimeout: Duration = .seconds(10)
	private static let signInTimeout: Duration = .seconds(20)
	private static let silenceLimit: Duration = .seconds(60)
	private static let requestLimit: Duration = .seconds(5 * 60)
	private static let aliveInterval: Duration = .seconds(10)
	private static let aliveTimeout: Duration = .seconds(5)
	private static let creditUnit = 64 * 1024
	private static let targetCredits = 128
	private static let maxCredits = 0xFFFF
	private static let maxTransferLength = 256 * 1024
	private static let maxFrameLengthBeforeSignIn = 128 * 1024
	private static let frameLengthAllowance = 64 * 1024
	private static let readLength = 32 * 1024
	private static let validateNegotiationCode: UInt32 = 0x0014_0204
	private static let lostSessionStatuses: Set<SMBStatus> = [.networkSessionExpired, .userSessionDeleted, .networkNameDeleted]
	/// The answers to a login that the user can only solve by signing in differently.
	private static let rejectedLoginStatuses: Set<SMBStatus> = [.logonFailure, .wrongPassword, .noSuchUser, .accountRestriction, .invalidLogonHours, .passwordExpired, .passwordMustChange, .accountDisabled, .accountExpired, .accountLockedOut, .logonTypeNotGranted]

	private let account: SMBAccount
	private let offer: SMBNegotiationOffer
	private let timing: SMBTiming
	private nonisolated let transport: any TCPTransport

	private var negotiation: SMBNegotiationResult?
	private var protection: SMBMessageProtection?
	private var preauthenticationHash = Data(count: SHA512.byteCount)
	private var sessionID: UInt64 = 0
	private var treeID: UInt32 = 0
	private var encryptsMessages = false
	private var isReady = false

	private var nextMessageID: UInt64 = 0
	private var credits = 1
	private var creditWaiters = [CreditWaiter]()
	/// The waiters that got their credits but haven't sent their request yet.
	private var resumedWaiterCount = 0
	private var pendingRequests = [UInt64: PendingRequest]()
	private var lastArrival: ContinuousClock.Instant
	private var endReason: EndReason?
	private var watchdog: Task<Void, Never>?
	private var aliveCheck: Task<Bool, Never>?

	private init(account: SMBAccount, offer: SMBNegotiationOffer, timing: SMBTiming, transport: any TCPTransport) {
		self.account = account
		self.offer = offer
		self.timing = timing
		self.transport = transport
		self.lastArrival = timing.now()
	}

	deinit {
		transport.close()
	}

	/**
	 Connects, signs in and connects the share, for which it has 20 seconds.

	 - Parameter previousSessionID: The ID of the client's last session with the server, which ends it and closes its files, or 0.
	 - Throws: `CloudProviderError.unauthorized` for a rejected login, `SMBSetupError` for any other refusal, `LocalNetworkAccessDeniedError`, `SMBConnectionLostError` or `SMBError`.
	 */
	static func open(_ share: SMBShareAddress, offer: SMBNegotiationOffer, previousSessionID: UInt64, timing: SMBTiming, transport: any TCPTransport) async throws -> SMBSession {
		let session = SMBSession(account: share.account, offer: offer, timing: timing, transport: transport)
		let timer = Task {
			try await timing.sleep(signInTimeout)
			await session.end(.lost(TCPConnectionError.timedOut, isTimeLimit: true))
		}
		defer { timer.cancel() }
		do {
			try await session.connect()
			try await session.negotiate()
			try await session.signIn(previousSessionID: previousSessionID)
			try await session.connectShare(share)
			return session
		} catch {
			transport.close()
			if case let SMBError.status(code) = error {
				throw SMBSetupError(step: .signIn, status: SMBStatus(rawValue: code))
			}
			throw error
		}
	}

	// MARK: - State

	var id: UInt64 {
		return sessionID
	}

	var serverIdentity: ServerIdentity? {
		return negotiation.map { ServerIdentity(guid: $0.serverGUID, dialect: $0.dialect) }
	}

	/// The most data that the next `READ` or `WRITE` can transfer, with the credits that the server has granted so far.
	func maxTransferLength(for command: SMBCommand) -> Int {
		guard let negotiation else {
			return SMBSession.creditUnit
		}
		let limit = min(SMBSession.maxTransferLength, command == .write ? negotiation.maxWriteLength : negotiation.maxReadLength)
		return min(limit, SMBSession.creditUnit * (supportsMultipleCredits ? max(1, credits) : 1))
	}

	/// Whether the session can take a request. If nothing has arrived for a while, it asks the server first, because a connection that died while the process was suspended looks like an open one.
	func isAlive() async -> Bool {
		if let aliveCheck {
			return await aliveCheck.value
		}
		guard endReason == nil else {
			return false
		}
		guard isReady, unansweredRequests.isEmpty, lastArrival.duration(to: timing.now()) > SMBSession.aliveInterval else {
			return true
		}
		let check = Task { await self.sendEcho() }
		aliveCheck = check
		defer { aliveCheck = nil }
		return await check.value
	}

	/// Ends the connection and fails every request that waits for its reply.
	nonisolated func close() {
		transport.close()
	}

	// MARK: - Requests

	/**
	 Sends the request and waits for its final reply.

	 A cancelled task sends nothing and stops waiting for credits, but a request that was sent runs to its reply. So a caller needs no check of its own right before a request.

	 - Returns: The reply, whose status can be an error.
	 - Throws: `SMBConnectionLostError` if the connection ended, `SMBError` if the server broke the protocol, or `CancellationError`.
	 */
	func send(_ request: SMBRequest) async throws -> SMBReply {
		try Task.checkCancellation()
		guard await isAlive() else {
			throw endError(wasSent: false)
		}
		try Task.checkCancellation()
		return try await exchange(request)
	}

	/// Sends the request and returns the message of its reply, unless the reply's status is an error.
	func perform(_ request: SMBRequest) async throws -> Data {
		let reply = try await send(request)
		guard reply.header.status == .success else {
			throw SMBError.status(reply.header.status.rawValue)
		}
		return reply.message
	}

	private func exchange(_ request: SMBRequest, isNegotiationCheck: Bool = false) async throws -> SMBReply {
		let charge = supportsMultipleCredits ? 1 + max(0, request.chargedLength - 1) / SMBSession.creditUnit : 1
		try await takeCredits(charge)
		// The ID, the registration and the handover to the transport follow each other without a suspension, so requests are sent in the order of their IDs.
		if endReason != nil {
			throw endError(wasSent: false)
		}
		let messageID = nextMessageID
		nextMessageID += UInt64(charge)
		let packet = try makePacket(for: request, messageID: messageID, charge: charge, isNegotiationCheck: isNegotiationCheck)
		pendingRequests[messageID] = PendingRequest(command: request.command, maxOutputLength: request.maxOutputLength, isEncrypted: encryptsMessages, isNegotiationCheck: isNegotiationCheck, sentAt: timing.now())
		startWatchdog()
		do {
			try await transport.write(packet)
		} catch {
			end(.lost(error, isTimeLimit: false))
		}
		return try await reply(to: messageID)
	}

	private func reply(to messageID: UInt64) async throws -> SMBReply {
		if let result = pendingRequests[messageID]?.result {
			pendingRequests[messageID] = nil
			return try result.get()
		}
		return try await withCheckedThrowingContinuation { continuation in
			pendingRequests[messageID]?.continuation = continuation
		}
	}

	private func finishRequest(_ messageID: UInt64, with result: Result<SMBReply, any Error>) {
		guard let continuation = pendingRequests[messageID]?.continuation else {
			// The request is still being handed over, and `reply(to:)` picks the result up.
			pendingRequests[messageID]?.result = result
			return
		}
		pendingRequests[messageID] = nil
		continuation.resume(with: result)
	}

	private var unansweredRequests: [PendingRequest] {
		return pendingRequests.values.filter { $0.result == nil }
	}

	private func makePacket(for request: SMBRequest, messageID: UInt64, charge: Int, isNegotiationCheck: Bool) throws -> Data {
		var header = SMBHeader(command: request.command.rawValue, credits: UInt16(min(SMBSession.maxCredits, charge + max(0, SMBSession.targetCredits - credits))), messageID: messageID)
		header.creditCharge = supportsMultipleCredits ? UInt16(charge) : 0
		header.treeID = treeID
		header.sessionID = sessionID
		let isSigned = protection != nil && (!encryptsMessages || isNegotiationCheck)
		if isSigned {
			header.flags.insert(.signed)
		}
		let messageLength = SMBHeader.length + request.body.count + request.payload.count
		var writer = SMBByteWriter(capacity: SMBFrame.headerLength + messageLength)
		if !encryptsMessages {
			writer.append(SMBFrame.header(forLength: messageLength))
		}
		let messageStart = writer.data.count
		header.encode(to: &writer)
		writer.append(request.body)
		writer.append(request.payload)
		var packet = writer.data
		if isSigned, let protection {
			let signature = protection.signature(of: packet[messageStart...])
			packet.replaceSubrange(messageStart + SMBHeader.signatureRange.lowerBound ..< messageStart + SMBHeader.signatureRange.upperBound, with: signature)
		}
		if protection == nil {
			updatePreauthenticationHash(with: packet[messageStart...])
		}
		if encryptsMessages, let frame = try protection?.encrypt(packet, sessionID: sessionID) {
			return SMBFrame.header(forLength: frame.count) + frame
		}
		return packet
	}

	// MARK: - Credits

	private var supportsMultipleCredits: Bool {
		guard let negotiation else {
			return false
		}
		return negotiation.dialect > .smb202 && negotiation.capabilities.contains(.largeMTU)
	}

	/// Takes the credits that a request costs, in the order of the calls.
	private func takeCredits(_ charge: Int) async throws {
		if creditWaiters.isEmpty, credits >= charge {
			credits -= charge
			return
		}
		guard endReason == nil else {
			throw endError(wasSent: false)
		}
		let id = UUID()
		try await withTaskCancellationHandler {
			try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
				guard !Task.isCancelled else {
					continuation.resume(throwing: CancellationError())
					return
				}
				creditWaiters.append(CreditWaiter(id: id, charge: charge, continuation: continuation))
				grantCredits(0)
				checkForMissingCredits()
			}
		} onCancel: {
			Task { await self.cancelCreditWaiter(id) }
		}
		resumedWaiterCount -= 1
		guard !Task.isCancelled else {
			// It was cancelled between getting the credits and going on.
			grantCredits(charge)
			checkForMissingCredits()
			throw CancellationError()
		}
	}

	private func cancelCreditWaiter(_ id: UUID) {
		guard let index = creditWaiters.firstIndex(where: { $0.id == id }) else {
			return
		}
		creditWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
		grantCredits(0)
	}

	private func grantCredits(_ count: Int) {
		credits = min(SMBSession.maxCredits, credits + count)
		while let waiter = creditWaiters.first, credits >= waiter.charge {
			credits -= waiter.charge
			resumedWaiterCount += 1
			creditWaiters.removeFirst().continuation.resume()
		}
	}

	/// Ends the connection if requests wait for credits that no outstanding reply can bring.
	private func checkForMissingCredits() {
		if !creditWaiters.isEmpty, resumedWaiterCount == 0, unansweredRequests.isEmpty {
			end(.violation(SMBError.unexpectedResponse))
		}
	}

	// MARK: - Replies

	private func startReader() {
		Task.detached { [weak self, transport] in
			do {
				while true {
					let length = try await SMBFrame.length(fromHeader: transport.read(exactly: SMBFrame.headerLength))
					guard let maxLength = await self?.noteArrival() else {
						return
					}
					guard (1 ... maxLength).contains(length) else {
						throw SMBError.unexpectedResponse
					}
					var frame = Data(capacity: length)
					while frame.count < length {
						try await frame.append(transport.read(exactly: min(SMBSession.readLength, length - frame.count)))
						_ = await self?.noteArrival()
					}
					await self?.receive(frame)
				}
			} catch let error as SMBError {
				await self?.end(.violation(error))
			} catch {
				await self?.end(.lost(error, isTimeLimit: false))
			}
		}
	}

	/// Returns the length of the longest frame that the server may send now.
	private func noteArrival() -> Int {
		lastArrival = timing.now()
		guard isReady else {
			return SMBSession.maxFrameLengthBeforeSignIn
		}
		return unansweredRequests.reduce(SMBSession.frameLengthAllowance) { $0 + $1.maxOutputLength }
	}

	/// Handles the replies of a frame. Without encryption, each has its own signature.
	private func receive(_ frame: Data) {
		do {
			let isEncrypted = frame.starts(with: SMBTransformHeader.protocolID)
			let messages: Data
			if isEncrypted {
				guard let protection else {
					throw SMBError.unexpectedResponse
				}
				messages = try protection.decrypt(frame, sessionID: sessionID)
			} else {
				messages = frame
			}
			var offset = 0
			var nextOffset = 0
			repeat {
				var reader = SMBByteReader(messages)
				try reader.seek(to: offset)
				let header = try SMBHeader(from: &reader)
				nextOffset = Int(header.nextOffset)
				// A shorter message would end within its header, whose signature field is read from it.
				guard nextOffset == 0 || nextOffset >= SMBHeader.length else {
					throw SMBError.unexpectedResponse
				}
				let message = try reader.bytes(at: offset, count: nextOffset > 0 ? nextOffset : messages.count - offset)
				try handle(SMBReply(header: header, message: message), isEncrypted: isEncrypted)
				offset += nextOffset
			} while nextOffset > 0 && endReason == nil
		} catch {
			end(.violation(error))
		}
	}

	private func handle(_ reply: SMBReply, isEncrypted: Bool) throws {
		let header = reply.header
		guard header.flags.contains(.serverToClient) else {
			throw SMBError.unexpectedResponse
		}
		guard header.messageID != SMBHeader.unsolicitedMessageID else {
			return
		}
		// Such an answer proves nothing, because anyone on the way can forge an unsigned one. It only ends the connection.
		guard !SMBSession.lostSessionStatuses.contains(header.status) else {
			end(.lost(SMBError.status(header.status.rawValue), isTimeLimit: false))
			return
		}
		let request = pendingRequests[header.messageID].flatMap { $0.result == nil ? $0 : nil }
		if let protection, !isEncrypted, !header.isInterim {
			guard request?.isEncrypted != true, protection.isSigned(reply.message, header: header) else {
				throw request?.isNegotiationCheck == true ? SMBError.insecureNegotiation : SMBError.signatureMismatch
			}
		}
		guard let request else {
			return
		}
		guard header.command == request.command.rawValue else {
			throw SMBError.unexpectedResponse
		}
		if !header.isInterim {
			if protection == nil, request.command == .negotiate || header.status == .moreProcessingRequired {
				updatePreauthenticationHash(with: reply.message)
			}
			finishRequest(header.messageID, with: .success(reply))
		}
		grantCredits(Int(header.credits))
		checkForMissingCredits()
	}

	// MARK: - End

	private func end(_ reason: EndReason) {
		guard endReason == nil else {
			return
		}
		CloudAccessDDLogDebug("SMBSession: connection ended: \(reason)")
		endReason = reason
		transport.close()
		let waiters = creditWaiters
		creditWaiters = []
		for waiter in waiters {
			waiter.continuation.resume(throwing: endError(wasSent: false))
		}
		for (messageID, request) in pendingRequests where request.result == nil {
			finishRequest(messageID, with: .failure(endError(wasSent: true)))
		}
	}

	private func endError(wasSent: Bool) -> any Error {
		switch endReason {
		case let .lost(error, isTimeLimit):
			return SMBConnectionLostError(underlyingError: error, isTimeLimit: isTimeLimit, wasSent: wasSent, phase: phase)
		case let .violation(error):
			return error
		case nil:
			return SMBConnectionLostError(underlyingError: TCPConnectionError.closedByPeer, isTimeLimit: false, wasSent: wasSent, phase: phase)
		}
	}

	private var phase: SMBConnectionLostError.Phase {
		if isReady {
			return .ready
		}
		if negotiation != nil {
			return .signingIn
		}
		return nextMessageID > 0 ? .negotiating : .connecting
	}

	// MARK: - Time Limits

	private func startWatchdog() {
		guard watchdog == nil else {
			return
		}
		watchdog = Task.detached { [weak self, timing] in
			while let delay = await self?.checkTimeLimits() {
				guard await (try? timing.sleep(delay)) != nil else {
					return
				}
			}
		}
	}

	/// Ends the connection if a limit has run out. Otherwise returns the time until the next limit can run out, or `nil` if no request waits.
	private func checkTimeLimits() -> Duration? {
		guard endReason == nil, let oldestSentAt = unansweredRequests.map(\.sentAt).min() else {
			watchdog = nil
			return nil
		}
		let limit = min(max(lastArrival, oldestSentAt) + SMBSession.silenceLimit, oldestSentAt + SMBSession.requestLimit)
		let remaining = timing.now().duration(to: limit)
		guard remaining > .zero else {
			end(.lost(TCPConnectionError.timedOut, isTimeLimit: true))
			return nil
		}
		return remaining
	}

	private func sendEcho() async -> Bool {
		let timer = Task {
			try await self.timing.sleep(SMBSession.aliveTimeout)
			self.end(.lost(TCPConnectionError.timedOut, isTimeLimit: false))
		}
		defer { timer.cancel() }
		return await (try? exchange(.echo)) != nil
	}

	// MARK: - Sign-In

	private func connect() async throws {
		do {
			try await transport.connect(host: account.host, port: account.port, timeout: SMBSession.connectTimeout)
		} catch let error as LocalNetworkAccessDeniedError {
			throw error
		} catch {
			end(.lost(error, isTimeLimit: false))
			throw endError(wasSent: false)
		}
		lastArrival = timing.now()
		startReader()
	}

	private func negotiate() async throws {
		let reply = try await exchange(SMBRequest(command: .negotiate, body: offer.encodeRequest(salt: .random(count: 32))))
		guard reply.header.status == .success else {
			throw SMBError.status(reply.header.status.rawValue)
		}
		negotiation = try SMBNegotiationResult(reply.message, offer: offer)
	}

	private func signIn(previousSessionID: UInt64) async throws {
		let login = SMBNTLM(username: account.username, password: account.password, domain: account.domain, host: account.host)
		let challengeReply = try await exchange(.sessionSetup(token: SPNEGO.initialToken(login.negotiateMessage), previousSessionID: previousSessionID))
		let challengeSetup = try checkSessionSetup(challengeReply, expecting: .moreProcessingRequired)
		sessionID = challengeReply.header.sessionID
		let challenge = try SPNEGO.Response(challengeSetup.token)
		guard challenge.state != .reject, challenge.state != .acceptCompleted, let challengeMessage = challenge.responseToken else {
			throw SMBError.unexpectedResponse
		}
		let authentication = try login.authenticate(challengeMessage: challengeMessage)
		let mic = NTLMSignature.sign(SPNEGO.mechanismList, from: .client, exportedSessionKey: authentication.exportedSessionKey)
		let finalReply = try await exchange(.sessionSetup(token: SPNEGO.finalToken(authentication.message, mechanismListMIC: mic), previousSessionID: previousSessionID))
		let finalSetup = try checkSessionSetup(finalReply, expecting: .success)
		try startProtection(with: authentication, finalReply: finalReply, encrypts: finalSetup.flags.contains(.encryptData))
		let result = try SPNEGO.Response(finalSetup.token)
		guard result.state == .acceptCompleted else {
			throw SMBError.unexpectedResponse
		}
		if let serverMIC = result.mechanismListMIC {
			let expectedMIC = NTLMSignature.sign(SPNEGO.mechanismList, from: .server, exportedSessionKey: authentication.exportedSessionKey)
			guard SMBCrypto.isEqualInConstantTime(serverMIC, expectedMIC) else {
				throw SMBError.signatureMismatch
			}
		}
	}

	private func checkSessionSetup(_ reply: SMBReply, expecting expectedStatus: SMBStatus) throws -> SMBResponse.SessionSetup {
		let status = reply.header.status
		guard status == .success || status == .moreProcessingRequired else {
			CloudAccessDDLogDebug("SMBSession: the server refused the login with \(status)")
			throw SMBSession.rejectedLoginStatuses.contains(status) ? CloudProviderError.unauthorized : SMBError.status(status.rawValue)
		}
		let setup = try SMBResponse.SessionSetup(reply.message)
		if status == .success, !setup.flags.isDisjoint(with: [.guest, .anonymous]) {
			throw SMBError.guestSession
		}
		guard status == expectedStatus else {
			throw SMBError.unexpectedResponse
		}
		return setup
	}

	/// Derives the keys and checks the login's last reply with them. Every later message is protected.
	private func startProtection(with authentication: SMBNTLM.Authentication, finalReply: SMBReply, encrypts: Bool) throws {
		guard let negotiation else {
			throw SMBError.unexpectedResponse
		}
		let protection = SMBMessageProtection(sessionKey: authentication.exportedSessionKey, dialect: negotiation.dialect, cipher: negotiation.cipher, preauthenticationHash: preauthenticationHash)
		guard protection.isSigned(finalReply.message, header: finalReply.header) else {
			throw SMBError.signatureMismatch
		}
		self.protection = protection
		if encrypts {
			try startEncryption()
		}
	}

	private func startEncryption() throws {
		guard protection?.canEncrypt == true else {
			throw SMBError.encryptionUnavailable
		}
		encryptsMessages = true
	}

	private func connectShare(_ share: SMBShareAddress) async throws {
		let reply = try await exchange(.treeConnect(path: "\\\\\(account.host)\\\(share.name)"))
		guard reply.header.status == .success else {
			throw SMBSetupError(step: .share, status: reply.header.status)
		}
		let tree = try SMBResponse.TreeConnect(reply.message)
		guard tree.shareType == share.type.rawValue else {
			throw SMBSetupError(step: .share, status: .badDeviceType)
		}
		treeID = reply.header.treeID
		if tree.encryptsData {
			try startEncryption()
		}
		if let negotiation, negotiation.dialect < .smb311 {
			try await validateNegotiation(negotiation)
		}
		isReady = true
	}

	/// Asks the server to confirm the offer and its answer in a signed message, because the negotiation itself wasn't protected. SMB 3.1.1 protects it through the keys instead.
	private func validateNegotiation(_ negotiation: SMBNegotiationResult) async throws {
		let reply = try await exchange(.ioctl(SMBSession.validateNegotiationCode, fileID: .none, input: offer.encodeValidation(), maxOutputLength: 24), isNegotiationCheck: true)
		switch reply.header.status {
		case .success:
			guard try negotiation.isConfirmed(byValidation: SMBResponse.ioctlOutput(reply.message)) else {
				throw SMBError.insecureNegotiation
			}
		case .accessDenied:
			throw SMBError.insecureNegotiation
		default:
			// Older servers don't know the request, but their signed answer proves that they got it.
			break
		}
	}

	private func updatePreauthenticationHash(with message: Data) {
		preauthenticationHash = Data(SHA512.hash(data: preauthenticationHash + message))
	}
}
