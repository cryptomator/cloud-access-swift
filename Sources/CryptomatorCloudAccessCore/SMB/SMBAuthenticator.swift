//
//  SMBAuthenticator.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

public enum SMBAuthenticatorError: Error {
	/// The server has no share with files of that name.
	case shareNotFound
	/// The server accepted the login, but the user has no access to the share.
	case shareAccessDenied
	/// The server speaks only SMB 1, which the library doesn't support because it isn't secure.
	case unsupportedProtocolVersion
	/// The server ignored the username and password and admitted the user as a guest, which the library refuses.
	case guestAccessOnly
	/// The user denied the app the access to devices in the local network, which they can allow in the Settings app, or hasn't answered iOS's question yet.
	case localNetworkAccessDenied
}

public enum SMBAuthenticator {
	private static let transceivePipeCode: UInt32 = 0x0011_C017
	private static let legacyNegotiationTimeout: Duration = .seconds(10)

	/**
	 Checks that the server of the credential accepts the login and lets the user access the share.

	 It doesn't open the share's top level, because a user can have access to a folder in the share only.

	 - Throws: `CloudProviderError.unauthorized` if the server rejects the username or the password, `CloudProviderError.noInternetConnection` if the server can't be reached, `CancellationError` if the task is cancelled, `SMBAuthenticatorError`, or `SMBError` for any other failure.
	 */
	public static func verifyCredential(_ credential: SMBCredential) async throws {
		try await verifyCredential(credential, makeTransport: { TCPConnection() })
	}

	/**
	 Lists the names of the shares that hold files, without the administrative ones such as `C$`.

	 A server can refuse the list to a user who can access its shares, so let the user type a name as well.

	 - Throws: The errors of `verifyCredential(_:)`, except for `SMBAuthenticatorError.shareNotFound` and `SMBAuthenticatorError.shareAccessDenied`, or `SMBError` if the server refuses the list.
	 */
	public static func listShares(host: String, port: UInt16 = 445, username: String, password: String, domain: String? = nil) async throws -> [String] {
		let account = SMBAccount(host: host, port: port, username: username, password: password, domain: domain)
		return try await listShares(of: account, makeTransport: { TCPConnection() })
	}

	static func verifyCredential(_ credential: SMBCredential, timing: SMBTiming = SMBTiming(), makeTransport: @escaping @Sendable () -> any TCPTransport) async throws {
		try Task.checkCancellation()
		let connection = SMBConnection(credential.shareAddress, timing: timing, makeTransport: makeTransport)
		try await convertingErrors(account: credential.shareAddress.account, timing: timing, makeTransport: makeTransport) {
			do {
				_ = try await connection.session()
			} catch let error as SMBSetupError where error.step == .share {
				switch error.status {
				case .badNetworkName, .badDeviceType:
					throw SMBAuthenticatorError.shareNotFound
				case .accessDenied:
					throw SMBAuthenticatorError.shareAccessDenied
				default:
					throw error
				}
			}
		}
		await connection.close()
		// The login goes on when the task is cancelled, because it runs in a task of its own.
		try Task.checkCancellation()
	}

	/// Tries again once on a new connection if the server disconnects the pipe. Samba does that now and then, probably while it still starts the process that answers.
	static func listShares(of account: SMBAccount, timing: SMBTiming = SMBTiming(), makeTransport: @escaping @Sendable () -> any TCPTransport) async throws -> [String] {
		let shares = try await convertingErrors(account: account, timing: timing, makeTransport: makeTransport) {
			do {
				return try await requestShares(of: account, timing: timing, makeTransport: makeTransport)
			} catch SMBError.status(SMBStatus.pipeDisconnected.rawValue) {
				CloudAccessDDLogDebug("SMBAuthenticator: the server disconnected the pipe, trying again")
				return try await requestShares(of: account, timing: timing, makeTransport: makeTransport)
			}
		}
		// Apple's server lists some shares twice.
		var names = [String]()
		for share in shares where share.isOrdinaryDisk && !names.contains(share.name) {
			names.append(share.name)
		}
		return names
	}

	// MARK: - Helpers

	private static func convertingErrors<Value>(account: SMBAccount, timing: SMBTiming, makeTransport: () -> any TCPTransport, _ body: () async throws -> Value) async throws -> Value {
		do {
			return try await body()
		} catch SMBError.guestSession {
			throw SMBAuthenticatorError.guestAccessOnly
		} catch is LocalNetworkAccessDeniedError {
			throw SMBAuthenticatorError.localNetworkAccessDenied
		} catch let error as SMBSetupError {
			throw error.publicError
		} catch let error as SMBConnectionLostError {
			CloudAccessDDLogDebug("SMBAuthenticator: connection lost: \(error)")
			try Task.checkCancellation()
			let speaksOnlySMB1 = if error.phase == .negotiating, !error.isTimeLimit {
				await speaksSMB1(account: account, timing: timing, transport: makeTransport())
			} else {
				false
			}
			try Task.checkCancellation()
			throw speaksOnlySMB1 ? SMBAuthenticatorError.unsupportedProtocolVersion : CloudProviderError.noInternetConnection
		}
	}

	/// Whether the server answers the first message of SMB 1 with a message of SMB 1.
	private static func speaksSMB1(account: SMBAccount, timing: SMBTiming, transport: any TCPTransport) async -> Bool {
		let timer = Task {
			try await timing.sleep(legacyNegotiationTimeout)
			transport.close()
		}
		defer {
			timer.cancel()
			transport.close()
		}
		do {
			try await transport.connect(host: account.host, port: account.port, timeout: legacyNegotiationTimeout)
			try await transport.write(SMBFrame.header(forLength: SMB1Negotiation.request.count) + SMB1Negotiation.request)
			_ = try await transport.read(exactly: SMBFrame.headerLength)
			return try await SMB1Negotiation.isReply(transport.read(exactly: SMB1Negotiation.protocolID.count))
		} catch {
			return false
		}
	}

	private static func requestShares(of account: SMBAccount, timing: SMBTiming, makeTransport: @escaping @Sendable () -> any TCPTransport) async throws -> [SMBShareList.Share] {
		try Task.checkCancellation()
		let connection = SMBConnection(SMBShareAddress(account: account, name: "IPC$", type: .pipe), timing: timing, makeTransport: makeTransport)
		do {
			let shares = try await requestShares(in: connection.session(), serverName: account.host)
			await connection.close()
			return shares
		} catch {
			await connection.close()
			throw error
		}
	}

	private static func requestShares(in session: SMBSession, serverName: String) async throws -> [SMBShareList.Share] {
		// The specification allows no sharing for a pipe.
		let options = SMBOpenOptions(access: [.readData, .writeData, .synchronize], sharing: [], createOptions: [])
		let pipe = try await SMBResponse.Create(session.perform(.create(path: SMBShareList.pipeName, options: options))).fileID
		let acknowledgment = try await SMBResponse.ioctlOutput(session.perform(.ioctl(transceivePipeCode, fileID: pipe, input: SMBShareList.bindPacket, maxOutputLength: SMBShareList.maxOutputLength)))
		try SMBShareList.checkBindAcknowledgment(SMBShareList.decodeFragment(acknowledgment))
		let reply = try await session.send(.ioctl(transceivePipeCode, fileID: pipe, input: SMBShareList.requestPacket(serverName: serverName), maxOutputLength: SMBShareList.maxOutputLength))
		var received = try SMBResponse.ioctlOutput(checked(reply))
		var receivedLength = received.count
		var stub = Data()
		while true {
			while let length = try SMBShareList.fragmentLength(received), received.count >= length {
				let fragment = try SMBShareList.decodeFragment(received.prefix(length))
				guard fragment.isFirst == stub.isEmpty else {
					throw SMBError.unexpectedResponse
				}
				try stub.append(SMBShareList.responseStub(of: fragment))
				received = received.dropFirst(length)
				if fragment.isLast {
					return try SMBShareList.decodeShares(stub)
				}
			}
			let data = try await SMBResponse.readData(checked(session.send(.read(pipe, offset: 0, length: SMBShareList.maxOutputLength))))
			receivedLength += data.count
			guard !data.isEmpty, receivedLength <= SMBShareList.maxAnswerLength else {
				throw SMBError.unexpectedResponse
			}
			received.append(data)
		}
	}

	/// Returns the message of a reply that holds an answer or, with `BUFFER_OVERFLOW`, a part of one.
	private static func checked(_ reply: SMBReply) throws -> Data {
		guard reply.header.status == .success || reply.header.status == .bufferOverflow else {
			throw SMBError.status(reply.header.status.rawValue)
		}
		return reply.message
	}
}
