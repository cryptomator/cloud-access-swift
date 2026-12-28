//
//  SFTPChannel.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import Foundation

/// The statuses of the SFTP protocol that the library tells apart.
enum SFTPStatus {
	static let noSuchFile = UInt32(LIBSSH2_FX_NO_SUCH_FILE)
	static let permissionDenied = UInt32(LIBSSH2_FX_PERMISSION_DENIED)
	static let failure = UInt32(LIBSSH2_FX_FAILURE)
	static let unsupported = UInt32(LIBSSH2_FX_OP_UNSUPPORTED)
}

/// An open file or folder on the server.
struct SFTPHandle {
	fileprivate let pointer: SSHPointer
}

struct SFTPFolderEntry {
	/// The bytes of the name, which can be anything, e.g., no valid UTF-8.
	let name: [UInt8]
	let attributes: SFTPAttributes
}

/// Memory at a fixed place, into which libssh2 reads across several calls. Only one call uses it at a time.
final class SFTPBuffer: @unchecked Sendable {
	let bytes: UnsafeMutableRawBufferPointer

	init(count: Int) {
		self.bytes = .allocate(byteCount: count, alignment: 1)
	}

	deinit {
		bytes.deallocate()
	}
}

/**
 The requests of one operation, which are sent on the channel that it owns.

 If the task is cancelled, no further request is sent and `CancellationError` is thrown. Only `close(_:)` is still sent, because it keeps the channel usable. A request that was sent still waits for its answer, except `write(_:to:didConfirm:)`, which can stop between two confirmations.
 */
struct SFTPChannel {
	private static let maxPathLength = 32 * 1024
	private static let maxNameLength = 32 * 1024

	private let connection: SSHConnection
	private let id: Int

	init(connection: SSHConnection, id: Int) {
		self.connection = connection
		self.id = id
	}

	// MARK: - Handles

	func openFileForReading(at path: [UInt8]) async throws -> SFTPHandle {
		return try await openFile(at: path, flags: UInt(LIBSSH2_FXF_READ), permissions: 0)
	}

	/// Creates the file with the permissions, from which the server can remove some. OpenSSH answers with the status 4 if an item has the name already.
	func createFile(at path: [UInt8], permissions: UInt32) async throws -> SFTPHandle {
		return try await openFile(at: path, flags: UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_EXCL), permissions: Int(permissions))
	}

	private func openFile(at path: [UInt8], flags: UInt, permissions: Int) async throws -> SFTPHandle {
		return try await open { $0.openFile(at: path, flags: flags, permissions: permissions, on: $1) }
	}

	func openFolder(at path: [UInt8]) async throws -> SFTPHandle {
		return try await open { $0.openFolder(at: path, on: $1) }
	}

	private func open(_ open: @escaping @Sendable (any SSHSession, SSHPointer) -> SSHPointer?) async throws -> SFTPHandle {
		try Task.checkCancellation()
		return try await SFTPHandle(pointer: connection.openHandle(onChannel: id, open))
	}

	/// Must be called only after every request on the handle was answered completely. Otherwise leave the handle open, which gives up the channel.
	func close(_ handle: SFTPHandle) async throws {
		try await connection.closeHandle(handle.pointer, ofChannel: id)
	}

	/// Returns the number of bytes read, or 0 at the end of the file.
	func read(from handle: SFTPHandle, into buffer: SFTPBuffer) async throws -> Int {
		return try await call { session, sftp in
			let count = session.read(from: handle.pointer, into: buffer.bytes)
			return SSHCallResult(Int32(count), statusOf: sftp, in: session, value: count)
		}
	}

	/// Returns once the server has confirmed all of the data, and passes each confirmed number of bytes to `didConfirm`.
	func write(_ data: Data, to handle: SFTPHandle, didConfirm: (Int) -> Void) async throws {
		var remaining = data[...]
		while !remaining.isEmpty {
			let bytes = remaining
			let count = try await call { session, sftp -> SSHCallResult<Int> in
				let count = bytes.withUnsafeBytes { session.write($0, to: handle.pointer) }
				guard count != 0 else {
					return .again
				}
				return SSHCallResult(Int32(count), statusOf: sftp, in: session, value: count)
			}
			remaining = remaining.dropFirst(count)
			didConfirm(count)
		}
	}

	func synchronize(_ handle: SFTPHandle) async throws {
		try await call { SSHCallResult($0.synchronize(handle.pointer), statusOf: $1, in: $0) }
	}

	func attributes(of handle: SFTPHandle) async throws -> SFTPAttributes {
		return try await attributesCall { $0.attributes(ofHandle: handle.pointer, &$2) }
	}

	func setPermissions(_ permissions: UInt32, of handle: SFTPHandle) async throws {
		try await call { SSHCallResult($0.setPermissions(permissions, ofHandle: handle.pointer), statusOf: $1, in: $0) }
	}

	/// Passes the entries of the open folder to `body`, which can send other requests on the channel, because none of the listing is unfinished then.
	func forEachEntry(of folder: SFTPHandle, _ body: (SFTPFolderEntry) async throws -> Void) async throws {
		let nameBuffer = SFTPBuffer(count: SFTPChannel.maxNameLength)
		while let entry = try await readEntry(of: folder, nameBuffer) {
			try await body(entry)
		}
	}

	/// Returns the next entry of the folder, or `nil` after the last one. libssh2 asks the server only once it has no entry left. Until that request is finished, no other one may use the channel, because libssh2 can still have to send a part of it.
	private func readEntry(of folder: SFTPHandle, _ nameBuffer: SFTPBuffer) async throws -> SFTPFolderEntry? {
		return try await call { session, sftp in
			var attributes: SFTPAttributes?
			let count = session.readFolder(folder.pointer, name: nameBuffer.bytes, &attributes)
			return SSHCallResult(count, statusOf: sftp, in: session, value: attributes.map { SFTPFolderEntry(name: Array(nameBuffer.bytes.prefix(Int(count))), attributes: $0) })
		}
	}

	// MARK: - Items

	func attributes(ofItemAt path: [UInt8], followsLink: Bool) async throws -> SFTPAttributes {
		return try await attributesCall { $0.attributes(ofItemAt: path, followsLink: followsLink, &$2, on: $1) }
	}

	/// Returns the absolute path of the item, with every link followed.
	func resolve(_ path: [UInt8]) async throws -> [UInt8] {
		let buffer = SFTPBuffer(count: SFTPChannel.maxPathLength)
		return try await call { session, sftp in
			let count = session.resolve(path, into: buffer.bytes, on: sftp)
			return SSHCallResult(count, statusOf: sftp, in: session, value: Array(buffer.bytes.prefix(Int(count))))
		}
	}

	/// Returns the bytes that the user can still write to the file system of the path.
	func freeSpace(at path: [UInt8]) async throws -> UInt64 {
		return try await call { session, sftp in
			var byteCount: UInt64 = 0
			let code = session.freeSpace(at: path, &byteCount, on: sftp)
			return SSHCallResult(code, statusOf: sftp, in: session, value: byteCount)
		}
	}

	/// Creates the folder with the server's default permissions.
	func createFolder(at path: [UInt8]) async throws {
		try await call { SSHCallResult($0.createFolder(at: path, permissions: 0o777, on: $1), statusOf: $1, in: $0) }
	}

	/// Removes a file or a link, but not the link's target.
	func removeFile(at path: [UInt8]) async throws {
		try await call { SSHCallResult($0.removeFile(at: path, on: $1), statusOf: $1, in: $0) }
	}

	/// Removes an empty folder.
	func removeFolder(at path: [UInt8]) async throws {
		try await call { SSHCallResult($0.removeFolder(at: path, on: $1), statusOf: $1, in: $0) }
	}

	/// OpenSSH answers with the status 4 if an item has the target's name already.
	func rename(_ source: [UInt8], to target: [UInt8]) async throws {
		try await call { SSHCallResult($0.rename(source, to: target, on: $1), statusOf: $1, in: $0) }
	}

	/// Puts the source in the place of the target in one step. Fails with the status 8, without a request, if the server can't do that.
	func replace(_ target: [UInt8], with source: [UInt8]) async throws {
		try await call { SSHCallResult($0.replace(target, with: source, on: $1), statusOf: $1, in: $0) }
	}

	func call<Value: Sendable>(_ attempt: @escaping @Sendable (any SSHSession, SSHPointer) -> SSHCallResult<Value>) async throws -> Value {
		try Task.checkCancellation()
		return try await connection.call(onChannel: id, attempt)
	}

	private func attributesCall(_ attempt: @escaping @Sendable (any SSHSession, SSHPointer, inout SFTPAttributes) -> Int32) async throws -> SFTPAttributes {
		return try await call { session, sftp in
			var attributes = SFTPAttributes()
			let code = attempt(session, sftp, &attributes)
			return SSHCallResult(code, statusOf: sftp, in: session, value: attributes)
		}
	}
}
