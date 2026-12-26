//
//  SSHSession.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessCore
import Foundation

/// A pointer that `SSHSession` returned. Only the connection that got it passes it back.
struct SSHPointer: Hashable, Sendable {
	let bitPattern: Int
}

struct SFTPAttributes: Equatable, Sendable {
	var size: UInt64?
	var permissions: UInt32?
	/// The seconds since 1970.
	var modificationTime: UInt32?

	var itemType: CloudItemType {
		switch permissions.map({ mode_t(truncatingIfNeeded: $0) & S_IFMT }) {
		case S_IFREG:
			return .file
		case S_IFDIR:
			return .folder
		case S_IFLNK:
			return .symlink
		default:
			return .unknown
		}
	}

	var lastModifiedDate: Date? {
		return modificationTime.map { Date(timeIntervalSince1970: TimeInterval($0)) }
	}
}

/**
 The functions of libssh2 that a connection calls. Tests replace them with a server in memory.

 None of them waits for the network. A function that returns `LIBSSH2_ERROR_EAGAIN`, or `nil` with that `lastError()`, has to be called again with the same arguments. Any other negative result is an error of libssh2. After `LIBSSH2_ERROR_SFTP_PROTOCOL`, `lastStatus(of:)` returns the server's status, or 0 if the answer itself can't be used.
 */
protocol SSHSession: AnyObject {
	func setPreferences(hostKeyMethods: String, ciphers: String) -> Int32
	func handshake() -> Int32
	func lastError() -> Int32
	/// The key that the server presented last, or `nil` before the handshake.
	func hostKey() -> Data?
	/// Returns `false` before the handshake. It compares without copying the key.
	func hasOtherHostKey(than key: Data) -> Bool

	func authenticationMethods(username: String) -> String?
	func isAuthenticated() -> Bool
	func authenticate(username: String, password: String) -> Int32
	func authenticate(username: String, privateKey: String, passphrase: String?) -> Int32
	/// Lets `SSHSocket.passwordPrompt` answer the server's questions.
	func authenticateByPrompt(username: String) -> Int32

	func openSFTP() -> SSHPointer?
	func lastStatus(of sftp: SSHPointer) -> UInt32
	func sendEndOfFile(of sftp: SSHPointer) -> Int32
	func shutDown(_ sftp: SSHPointer) -> Int32

	func openFile(at path: [UInt8], flags: UInt, permissions: Int, on sftp: SSHPointer) -> SSHPointer?
	func openFolder(at path: [UInt8], on sftp: SSHPointer) -> SSHPointer?
	func closeHandle(_ handle: SSHPointer) -> Int32
	func read(from handle: SSHPointer, into buffer: UnsafeMutableRawBufferPointer) -> Int
	func write(_ bytes: UnsafeRawBufferPointer, to handle: SSHPointer) -> Int
	func synchronize(_ handle: SSHPointer) -> Int32
	func attributes(ofHandle handle: SSHPointer, _ attributes: inout SFTPAttributes) -> Int32
	func setPermissions(_ permissions: UInt32, ofHandle handle: SSHPointer) -> Int32
	/// Returns the length of the next name in the folder, which it copies to `name`. A server can send an empty name, so only missing attributes show that there was no entry left.
	func readFolder(_ handle: SSHPointer, name: UnsafeMutableRawBufferPointer, _ attributes: inout SFTPAttributes?) -> Int32

	func attributes(ofItemAt path: [UInt8], followsLink: Bool, _ attributes: inout SFTPAttributes, on sftp: SSHPointer) -> Int32
	/// Returns the length of the absolute path without links, which it copies to `resolvedPath`.
	func resolve(_ path: [UInt8], into resolvedPath: UnsafeMutableRawBufferPointer, on sftp: SSHPointer) -> Int32
	func freeSpace(at path: [UInt8], _ bytes: inout UInt64, on sftp: SSHPointer) -> Int32
	func createFolder(at path: [UInt8], permissions: Int, on sftp: SSHPointer) -> Int32
	func removeFile(at path: [UInt8], on sftp: SSHPointer) -> Int32
	func removeFolder(at path: [UInt8], on sftp: SSHPointer) -> Int32
	func rename(_ source: [UInt8], to target: [UInt8], on sftp: SSHPointer) -> Int32
	/// Replaces a file at the target in one step, or fails with the status 8 without a request if the server can't.
	func replace(_ target: [UInt8], with source: [UInt8], on sftp: SSHPointer) -> Int32

	/// Frees the session and everything that belongs to it, apart from open handles.
	func free() -> Int32
}
