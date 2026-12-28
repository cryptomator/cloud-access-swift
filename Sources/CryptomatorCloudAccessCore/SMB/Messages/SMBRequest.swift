//
//  SMBRequest.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The handle of an open file or folder, valid only in the session that opened it.
struct SMBFileID: Equatable, Sendable {
	static let length = 16
	/// The value for a request that concerns no file.
	static let none = SMBFileID(rawValue: Data(repeating: 0xFF, count: length))

	let rawValue: Data
}

/// A request without its header, which the session adds.
struct SMBRequest: Sendable {
	let command: SMBCommand
	/// The fixed part of the body, along with every variable part but the payload.
	let body: Data
	/// The data of a `WRITE`, kept apart so that it is copied only once.
	var payload = Data()
	/// The largest variable part of the reply.
	var maxOutputLength = 0

	/// The length that decides how many credits the request costs.
	var chargedLength: Int {
		return max(payload.count, maxOutputLength)
	}
}

/// How to open an item (MS-SMB2 2.2.13).
struct SMBOpenOptions: Sendable {
	struct Access: OptionSet {
		let rawValue: UInt32

		/// Also the right to list a folder.
		static let readData = Access(rawValue: 0x0000_0001)
		static let writeData = Access(rawValue: 0x0000_0002)
		static let readAttributes = Access(rawValue: 0x0000_0080)
		static let delete = Access(rawValue: 0x0001_0000)
		static let synchronize = Access(rawValue: 0x0010_0000)
	}

	/// What others may do with the item while it is open.
	struct Sharing: OptionSet {
		let rawValue: UInt32

		static let read = Sharing(rawValue: 0x1)
		static let write = Sharing(rawValue: 0x2)
		static let delete = Sharing(rawValue: 0x4)
		static let all: Sharing = [.read, .write, .delete]
	}

	enum Disposition: UInt32 {
		case open = 1
		/// Fails if the name is taken.
		case create = 2
	}

	struct CreateOptions: OptionSet {
		let rawValue: UInt32

		static let directory = CreateOptions(rawValue: 0x0000_0001)
		static let nonDirectory = CreateOptions(rawValue: 0x0000_0040)
		/// Opens a link instead of its target.
		static let openReparsePoint = CreateOptions(rawValue: 0x0020_0000)
	}

	var access: Access
	var sharing: Sharing = .all
	var disposition = Disposition.open
	var createOptions: CreateOptions = .openReparsePoint
}

extension SMBRequest {
	private static let renameInformation: UInt8 = 10
	private static let dispositionInformation: UInt8 = 13

	static func sessionSetup(token: Data, previousSessionID: UInt64) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(25))
		writer.append(UInt8(0))
		writer.append(UInt8(SMBNegotiationOffer.securityMode))
		writer.appendZeros(8)
		writer.append(UInt16(SMBHeader.length + 24))
		writer.append(UInt16(token.count))
		writer.append(previousSessionID)
		writer.append(token)
		return SMBRequest(command: .sessionSetup, body: writer.data)
	}

	/// - Throws: `SMBError.status` if the path is too long for the request, as every request with a path does.
	static func treeConnect(path: String) throws -> SMBRequest {
		let path = try encodePath(path)
		var writer = SMBByteWriter()
		writer.append(UInt16(9))
		writer.append(UInt16(0))
		writer.append(UInt16(SMBHeader.length + 8))
		writer.append(UInt16(path.count))
		writer.append(path)
		return SMBRequest(command: .treeConnect, body: writer.data)
	}

	/// - Parameter path: The path below the share, separated by backslashes and without a leading one. The share's top level is empty.
	static func create(path: String, options: SMBOpenOptions) throws -> SMBRequest {
		let path = try encodePath(path)
		var writer = SMBByteWriter()
		writer.append(UInt16(57))
		writer.append(UInt16(0))
		// The server may impersonate the user.
		writer.append(UInt32(2))
		writer.appendZeros(16)
		writer.append(options.access.rawValue)
		writer.append(UInt32(0))
		writer.append(options.sharing.rawValue)
		writer.append(options.disposition.rawValue)
		writer.append(options.createOptions.rawValue)
		writer.append(UInt16(SMBHeader.length + 56))
		writer.append(UInt16(path.count))
		writer.appendZeros(8)
		// The variable part must not be empty.
		writer.append(path.isEmpty ? Data(count: 1) : path)
		return SMBRequest(command: .create, body: writer.data)
	}

	static func close(_ fileID: SMBFileID) -> SMBRequest {
		return SMBRequest(command: .close, body: handleBody(for: fileID))
	}

	static func flush(_ fileID: SMBFileID) -> SMBRequest {
		return SMBRequest(command: .flush, body: handleBody(for: fileID))
	}

	static func read(_ fileID: SMBFileID, offset: UInt64, length: Int) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(49))
		// The offset at which the server should place the data.
		writer.append(UInt8(SMBHeader.length + 16))
		writer.append(UInt8(0))
		writer.append(UInt32(length))
		writer.append(offset)
		writer.append(fileID.rawValue)
		writer.appendZeros(17)
		return SMBRequest(command: .read, body: writer.data, maxOutputLength: length)
	}

	static func write(_ fileID: SMBFileID, offset: UInt64, data: Data) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(49))
		writer.append(UInt16(SMBHeader.length + 48))
		writer.append(UInt32(data.count))
		writer.append(offset)
		writer.append(fileID.rawValue)
		writer.appendZeros(16)
		return SMBRequest(command: .write, body: writer.data, payload: data)
	}

	static func ioctl(_ controlCode: UInt32, fileID: SMBFileID, input: Data, maxOutputLength: Int) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(57))
		writer.append(UInt16(0))
		writer.append(controlCode)
		writer.append(fileID.rawValue)
		writer.append(UInt32(SMBHeader.length + 56))
		writer.append(UInt32(input.count))
		writer.appendZeros(12)
		writer.append(UInt32(maxOutputLength))
		// The control code is one of the file system.
		writer.append(UInt32(1))
		writer.append(UInt32(0))
		writer.append(input)
		return SMBRequest(command: .ioctl, body: writer.data, maxOutputLength: maxOutputLength)
	}

	static let echo: SMBRequest = {
		var writer = SMBByteWriter()
		writer.append(UInt16(4))
		writer.append(UInt16(0))
		return SMBRequest(command: .echo, body: writer.data)
	}()

	/// Asks for the next entries of the folder, whose handle keeps the position.
	static func queryDirectory(_ fileID: SMBFileID, maxOutputLength: Int) -> SMBRequest {
		let pattern = "*".utf16LittleEndianData
		var writer = SMBByteWriter()
		writer.append(UInt16(33))
		writer.append(SMBDirectoryEntry.informationClass)
		writer.append(UInt8(0))
		writer.append(UInt32(0))
		writer.append(fileID.rawValue)
		writer.append(UInt16(SMBHeader.length + 32))
		writer.append(UInt16(pattern.count))
		writer.append(UInt32(maxOutputLength))
		writer.append(pattern)
		return SMBRequest(command: .queryDirectory, body: writer.data, maxOutputLength: maxOutputLength)
	}

	static func queryInfo(_ fileID: SMBFileID, _ informationClass: SMBFileInformationClass) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(41))
		writer.append(SMBFileInformationClass.informationType)
		writer.append(informationClass.rawValue)
		writer.append(UInt32(informationClass.length))
		writer.appendZeros(16)
		writer.append(fileID.rawValue)
		return SMBRequest(command: .queryInfo, body: writer.data, maxOutputLength: informationClass.length)
	}

	/// Sets or clears the mark with which the server deletes the item once its last handle is closed.
	static func setDeletionMark(_ isMarked: Bool, on fileID: SMBFileID) -> SMBRequest {
		return setInfo(fileID, informationClass: dispositionInformation, Data([isMarked ? 1 : 0]))
	}

	/// - Parameter path: The new path below the share, as in `create(path:options:)`.
	static func rename(_ fileID: SMBFileID, to path: String, replaceExisting: Bool) throws -> SMBRequest {
		let path = try encodePath(path)
		var writer = SMBByteWriter()
		writer.append(UInt8(replaceExisting ? 1 : 0))
		writer.appendZeros(15)
		writer.append(UInt32(path.count))
		writer.append(path)
		return setInfo(fileID, informationClass: renameInformation, writer.data)
	}

	private static func setInfo(_ fileID: SMBFileID, informationClass: UInt8, _ information: Data) -> SMBRequest {
		var writer = SMBByteWriter()
		writer.append(UInt16(33))
		writer.append(SMBFileInformationClass.informationType)
		writer.append(informationClass)
		writer.append(UInt32(information.count))
		writer.append(UInt16(SMBHeader.length + 32))
		writer.appendZeros(6)
		writer.append(fileID.rawValue)
		writer.append(information)
		return SMBRequest(command: .setInfo, body: writer.data)
	}

	private static func encodePath(_ path: String) throws -> Data {
		let data = path.utf16LittleEndianData
		guard data.count <= Int(UInt16.max) else {
			throw SMBError.status(SMBStatus.nameTooLong.rawValue)
		}
		return data
	}

	private static func handleBody(for fileID: SMBFileID) -> Data {
		var writer = SMBByteWriter()
		writer.append(UInt16(24))
		writer.appendZeros(6)
		writer.append(fileID.rawValue)
		return writer.data
	}
}
