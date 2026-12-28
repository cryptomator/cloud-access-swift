//
//  SMBError.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// A failure of the SMB protocol. If the connection is lost or can't be made, it is `CloudProviderError.noInternetConnection` instead.
public enum SMBError: Error, Equatable {
	/// The server answered a request with this NTSTATUS. The library also throws it itself, e.g., `NAME_TOO_LONG` (0xC0000106) for a path that is too long for a request.
	case status(UInt32)
	/// The server sent a message that the library can't use.
	case unexpectedResponse
	/// The server sent a message without the right signature or encryption, which can mean that someone changed it on its way. The connection was closed.
	case signatureMismatch
	/// The server didn't confirm the protocol version that was negotiated, which can mean that someone on the way weakened the connection. The connection was closed.
	case insecureNegotiation
	/// The server or the share requires encryption, but the server supports none that the library supports.
	case encryptionUnavailable
	/// The server ignored the username and signed in a guest, which the library refuses.
	case guestSession
	/// The file changed while it was downloaded, also during a second attempt.
	case fileChangedDuringDownload
}

extension Error {
	/// Whether the messages of the server weren't protected as they have to be, which can mean an attack. An operation that depends on such a message throws the error and never reports it as a lost connection. It is dropped only if it doesn't change the outcome: when an item is closed at the end of an operation, and when a connection ends before a request is sent and is replaced by a new one.
	var isProtectionFailure: Bool {
		switch self as? SMBError {
		case .signatureMismatch, .insecureNegotiation, .encryptionUnavailable:
			return true
		case .status, .unexpectedResponse, .guestSession, .fileChangedDuringDownload, nil:
			return false
		}
	}
}

extension SMBError: CustomStringConvertible {
	public var description: String {
		switch self {
		case let .status(code):
			return "SMBError.status(\(SMBStatus(rawValue: code)))"
		case .unexpectedResponse:
			return "SMBError.unexpectedResponse"
		case .signatureMismatch:
			return "SMBError.signatureMismatch"
		case .insecureNegotiation:
			return "SMBError.insecureNegotiation"
		case .encryptionUnavailable:
			return "SMBError.encryptionUnavailable"
		case .guestSession:
			return "SMBError.guestSession"
		case .fileChangedDuringDownload:
			return "SMBError.fileChangedDuringDownload"
		}
	}
}

/// The NTSTATUS of a reply.
struct SMBStatus: RawRepresentable, Hashable, Sendable {
	let rawValue: UInt32

	/// Whether the server didn't find the item, its folder, or a folder on the way to it.
	var isNotFound: Bool {
		return [.objectNameNotFound, .objectPathNotFound, .notADirectory].contains(self)
	}

	static let success = SMBStatus(rawValue: 0x0000_0000)
	static let pending = SMBStatus(rawValue: 0x0000_0103)
	static let bufferOverflow = SMBStatus(rawValue: 0x8000_0005)
	static let noMoreFiles = SMBStatus(rawValue: 0x8000_0006)
	/// The path is or passes through a link that the client has to follow itself.
	static let stoppedOnSymlink = SMBStatus(rawValue: 0x8000_002D)
	static let noSuchFile = SMBStatus(rawValue: 0xC000_000F)
	static let endOfFile = SMBStatus(rawValue: 0xC000_0011)
	static let moreProcessingRequired = SMBStatus(rawValue: 0xC000_0016)
	static let accessDenied = SMBStatus(rawValue: 0xC000_0022)
	static let objectNameInvalid = SMBStatus(rawValue: 0xC000_0033)
	static let objectNameNotFound = SMBStatus(rawValue: 0xC000_0034)
	static let objectNameCollision = SMBStatus(rawValue: 0xC000_0035)
	static let objectPathNotFound = SMBStatus(rawValue: 0xC000_003A)
	static let sharingViolation = SMBStatus(rawValue: 0xC000_0043)
	static let quotaExceeded = SMBStatus(rawValue: 0xC000_0044)
	static let deletePending = SMBStatus(rawValue: 0xC000_0056)
	static let noSuchUser = SMBStatus(rawValue: 0xC000_0064)
	static let wrongPassword = SMBStatus(rawValue: 0xC000_006A)
	static let logonFailure = SMBStatus(rawValue: 0xC000_006D)
	static let accountRestriction = SMBStatus(rawValue: 0xC000_006E)
	static let invalidLogonHours = SMBStatus(rawValue: 0xC000_006F)
	static let passwordExpired = SMBStatus(rawValue: 0xC000_0071)
	static let accountDisabled = SMBStatus(rawValue: 0xC000_0072)
	static let diskFull = SMBStatus(rawValue: 0xC000_007F)
	static let pipeDisconnected = SMBStatus(rawValue: 0xC000_00B0)
	static let fileIsADirectory = SMBStatus(rawValue: 0xC000_00BA)
	static let networkNameDeleted = SMBStatus(rawValue: 0xC000_00C9)
	/// The share exists, but holds no files, e.g., that of a printer.
	static let badDeviceType = SMBStatus(rawValue: 0xC000_00CB)
	static let nameTooLong = SMBStatus(rawValue: 0xC000_0106)
	static let badNetworkName = SMBStatus(rawValue: 0xC000_00CC)
	static let directoryNotEmpty = SMBStatus(rawValue: 0xC000_0101)
	static let notADirectory = SMBStatus(rawValue: 0xC000_0103)
	static let cannotDelete = SMBStatus(rawValue: 0xC000_0121)
	static let logonTypeNotGranted = SMBStatus(rawValue: 0xC000_015B)
	static let accountExpired = SMBStatus(rawValue: 0xC000_0193)
	static let userSessionDeleted = SMBStatus(rawValue: 0xC000_0203)
	static let passwordMustChange = SMBStatus(rawValue: 0xC000_0224)
	static let accountLockedOut = SMBStatus(rawValue: 0xC000_0234)
	static let networkSessionExpired = SMBStatus(rawValue: 0xC000_035C)

	private static let names: [SMBStatus: String] = [
		.stoppedOnSymlink: "STOPPED_ON_SYMLINK",
		.accessDenied: "ACCESS_DENIED",
		.objectNameInvalid: "OBJECT_NAME_INVALID",
		.objectNameNotFound: "OBJECT_NAME_NOT_FOUND",
		.objectNameCollision: "OBJECT_NAME_COLLISION",
		.objectPathNotFound: "OBJECT_PATH_NOT_FOUND",
		.sharingViolation: "SHARING_VIOLATION",
		.quotaExceeded: "QUOTA_EXCEEDED",
		.deletePending: "DELETE_PENDING",
		.noSuchUser: "NO_SUCH_USER",
		.wrongPassword: "WRONG_PASSWORD",
		.logonFailure: "LOGON_FAILURE",
		.accountRestriction: "ACCOUNT_RESTRICTION",
		.invalidLogonHours: "INVALID_LOGON_HOURS",
		.passwordExpired: "PASSWORD_EXPIRED",
		.accountDisabled: "ACCOUNT_DISABLED",
		.diskFull: "DISK_FULL",
		.fileIsADirectory: "FILE_IS_A_DIRECTORY",
		.networkNameDeleted: "NETWORK_NAME_DELETED",
		.nameTooLong: "NAME_TOO_LONG",
		.badDeviceType: "BAD_DEVICE_TYPE",
		.badNetworkName: "BAD_NETWORK_NAME",
		.directoryNotEmpty: "DIRECTORY_NOT_EMPTY",
		.notADirectory: "NOT_A_DIRECTORY",
		.pipeDisconnected: "PIPE_DISCONNECTED",
		.cannotDelete: "CANNOT_DELETE",
		.logonTypeNotGranted: "LOGON_TYPE_NOT_GRANTED",
		.accountExpired: "ACCOUNT_EXPIRED",
		.userSessionDeleted: "USER_SESSION_DELETED",
		.passwordMustChange: "PASSWORD_MUST_CHANGE",
		.accountLockedOut: "ACCOUNT_LOCKED_OUT",
		.networkSessionExpired: "NETWORK_SESSION_EXPIRED"
	]
}

extension SMBStatus: CustomStringConvertible {
	var description: String {
		let code = "0x" + String(rawValue, radix: 16, uppercase: true)
		return SMBStatus.names[self].map { "\($0) \(code)" } ?? code
	}
}
