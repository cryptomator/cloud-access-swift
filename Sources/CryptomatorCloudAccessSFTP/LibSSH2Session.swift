//
//  LibSSH2Session.swift
//  CryptomatorCloudAccessSFTP
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import Foundation

/// What the callbacks of libssh2 reach through the session's abstract pointer.
private final class CallbackContext {
	let socket: SSHSocket
	/// The bytes that libssh2 holds.
	private(set) var allocatedByteCount = 0

	init(socket: SSHSocket) {
		self.socket = socket
	}

	static func from(_ abstract: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CallbackContext? {
		return abstract?.pointee.map { Unmanaged<CallbackContext>.fromOpaque($0).takeUnretainedValue() }
	}

	/// Changes the size of the memory, or allocates it if the pointer is `nil`. Beyond the limit, it fails and ends the connection.
	func reallocate(_ pointer: UnsafeMutableRawPointer?, _ count: Int) -> UnsafeMutableRawPointer? {
		let oldCount = malloc_size(pointer)
		guard allocatedByteCount - oldCount + count <= LibSSH2Session.maxAllocatedByteCount, let newPointer = realloc(pointer, count) else {
			socket.hasFailed = true
			return nil
		}
		allocatedByteCount += malloc_size(newPointer) - oldCount
		return newPointer
	}

	func free(_ pointer: UnsafeMutableRawPointer?) {
		allocatedByteCount -= malloc_size(pointer)
		Darwin.free(pointer)
	}
}

final class LibSSH2Session: SSHSession {
	/// libssh2 keeps every packet that it doesn't expect, also before the server has proven its identity. The limit is several times what transfers on all channels need.
	static let maxAllocatedByteCount = 8 * 1024 * 1024

	/// libssh2 counts its initializations without a lock, so it is initialized once and never shut down.
	private static let initialization = libssh2_init(0)

	private let session: OpaquePointer
	private let context: CallbackContext
	/// libssh2 wants a valid descriptor for the handshake and reads its flags, but the callbacks carry all bytes.
	private let descriptor: Int32

	/// The bytes that libssh2 holds, which are none after `free()`.
	var allocatedByteCount: Int {
		return context.allocatedByteCount
	}

	init(socket: SSHSocket) throws {
		guard LibSSH2Session.initialization == 0 else {
			throw SFTPError.protocolError(code: LibSSH2Session.initialization)
		}
		self.context = CallbackContext(socket: socket)
		self.descriptor = open("/dev/null", O_RDWR | O_NONBLOCK)
		guard descriptor >= 0 else {
			throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
		}
		let free: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Void = { CallbackContext.from($1)?.free($0) }
		// Swift imports the parenthesized type of this function pointer as an opaque pointer.
		let opaqueFree = unsafeBitCast(free, to: OpaquePointer.self)
		guard let session = libssh2_session_init_ex({ CallbackContext.from($1)?.reallocate(nil, $0) }, opaqueFree, { CallbackContext.from($2)?.reallocate($0, $1) }, Unmanaged.passUnretained(context).toOpaque()) else {
			close(descriptor)
			throw SFTPError.protocolError(code: LIBSSH2_ERROR_ALLOC)
		}
		self.session = session
		libssh2_session_set_blocking(session, 0)
		// The connection has time limits of its own. libssh2's would run out while a request still waits to be sent.
		libssh2_session_set_read_timeout(session, Int(Int32.max))
		setCallbacks()
	}

	deinit {
		close(descriptor)
	}

	private func setCallbacks() {
		let send: @convention(c) (libssh2_socket_t, UnsafeRawPointer?, Int, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int = { _, bytes, count, _, abstract in
			return CallbackContext.from(abstract)?.socket.send(UnsafeRawBufferPointer(start: bytes, count: count)) ?? -Int(EPIPE)
		}
		let receive: @convention(c) (libssh2_socket_t, UnsafeMutableRawPointer?, Int, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int = { _, buffer, count, _, abstract in
			return CallbackContext.from(abstract)?.socket.receive(into: UnsafeMutableRawBufferPointer(start: buffer, count: count)) ?? -Int(ECONNRESET)
		}
		let disconnect: @convention(c) (OpaquePointer?, Int32, UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Void = { _, _, _, _, _, _, abstract in
			CallbackContext.from(abstract)?.socket.didReceiveDisconnect = true
		}
		libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_SEND, unsafeBitCast(send, to: (@convention(c) () -> Void).self))
		libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_RECV, unsafeBitCast(receive, to: (@convention(c) () -> Void).self))
		libssh2_session_callback_set2(session, LIBSSH2_CALLBACK_DISCONNECT, unsafeBitCast(disconnect, to: (@convention(c) () -> Void).self))
	}

	// MARK: - Session

	func setPreferences(hostKeyMethods: String, ciphers: String) -> Int32 {
		for (method, names) in [(LIBSSH2_METHOD_HOSTKEY, hostKeyMethods), (LIBSSH2_METHOD_CRYPT_CS, ciphers), (LIBSSH2_METHOD_CRYPT_SC, ciphers)] {
			let result = libssh2_session_method_pref(session, method, names)
			guard result == 0 else {
				return result
			}
		}
		return 0
	}

	func handshake() -> Int32 {
		return libssh2_session_handshake(session, descriptor)
	}

	func lastError() -> Int32 {
		return libssh2_session_last_errno(session)
	}

	func hostKey() -> Data? {
		return hostKeyBytes().map { Data($0) }
	}

	func hasOtherHostKey(than key: Data) -> Bool {
		return hostKeyBytes().map { !$0.elementsEqual(key) } ?? false
	}

	private func hostKeyBytes() -> UnsafeRawBufferPointer? {
		var count = 0
		var type: Int32 = 0
		guard let bytes = libssh2_session_hostkey(session, &count, &type) else {
			return nil
		}
		return UnsafeRawBufferPointer(start: bytes, count: count)
	}

	func free() -> Int32 {
		return libssh2_session_free(session)
	}

	// MARK: - Login

	func authenticationMethods(username: String) -> String? {
		return libssh2_userauth_list(session, username, UInt32(username.utf8.count)).map { String(cString: $0) }
	}

	func isAuthenticated() -> Bool {
		return libssh2_userauth_authenticated(session) != 0
	}

	func authenticate(username: String, password: String) -> Int32 {
		return libssh2_userauth_password_ex(session, username, UInt32(username.utf8.count), password, UInt32(password.utf8.count), nil)
	}

	func authenticate(username: String, privateKey: String, passphrase: String?) -> Int32 {
		return libssh2_userauth_publickey_frommemory(session, username, username.utf8.count, nil, 0, privateKey, privateKey.utf8.count, passphrase)
	}

	func authenticateByPrompt(username: String) -> Int32 {
		let respond: @convention(c) (UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, Int32, Int32, UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?, UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Void = { _, _, _, _, count, prompts, responses, abstract in
			guard let context = CallbackContext.from(abstract), let prompts, let responses else {
				return
			}
			let answers = context.socket.passwordPrompt.answers(toQuestionsWithEcho: (0 ..< Int(count)).map { prompts[$0].echo != 0 })
			for (index, answer) in answers.enumerated() {
				// libssh2 frees the text.
				let bytes = Array(answer.utf8)
				let text = context.reallocate(nil, bytes.count + 1)
				text?.copyMemory(from: bytes + [0], byteCount: bytes.count + 1)
				responses[index].text = text?.assumingMemoryBound(to: CChar.self)
				responses[index].length = text == nil ? 0 : UInt32(bytes.count)
			}
		}
		return libssh2_userauth_keyboard_interactive_ex(session, username, UInt32(username.utf8.count), respond)
	}

	// MARK: - Channels

	func openSFTP() -> SSHPointer? {
		// After an opening that failed, the next call only cleans up and returns without an error.
		for _ in 0 ..< 2 {
			libssh2_session_set_last_error(session, 0, nil)
			if let sftp = SSHPointer(libssh2_sftp_init(session)) {
				return sftp
			}
			guard lastError() == 0 else {
				return nil
			}
		}
		return nil
	}

	func lastStatus(of sftp: SSHPointer) -> UInt32 {
		return UInt32(truncatingIfNeeded: libssh2_sftp_last_error(sftp.pointer))
	}

	func sendEndOfFile(of sftp: SSHPointer) -> Int32 {
		return libssh2_channel_send_eof(libssh2_sftp_get_channel(sftp.pointer))
	}

	func shutDown(_ sftp: SSHPointer) -> Int32 {
		return libssh2_sftp_shutdown(sftp.pointer)
	}

	// MARK: - Handles

	func openFile(at path: [UInt8], flags: UInt, permissions: Int, on sftp: SSHPointer) -> SSHPointer? {
		return withCharacters(of: path) { SSHPointer(libssh2_sftp_open_ex(sftp.pointer, $0, $1, flags, permissions, LIBSSH2_SFTP_OPENFILE)) }
	}

	func openFolder(at path: [UInt8], on sftp: SSHPointer) -> SSHPointer? {
		return withCharacters(of: path) { SSHPointer(libssh2_sftp_open_ex(sftp.pointer, $0, $1, 0, 0, LIBSSH2_SFTP_OPENDIR)) }
	}

	func closeHandle(_ handle: SSHPointer) -> Int32 {
		return libssh2_sftp_close_handle(handle.pointer)
	}

	func read(from handle: SSHPointer, into buffer: UnsafeMutableRawBufferPointer) -> Int {
		return libssh2_sftp_read(handle.pointer, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count)
	}

	func write(_ bytes: UnsafeRawBufferPointer, to handle: SSHPointer) -> Int {
		return libssh2_sftp_write(handle.pointer, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), bytes.count)
	}

	func synchronize(_ handle: SSHPointer) -> Int32 {
		return libssh2_sftp_fsync(handle.pointer)
	}

	func attributes(ofHandle handle: SSHPointer, _ attributes: inout SFTPAttributes) -> Int32 {
		var result = LIBSSH2_SFTP_ATTRIBUTES()
		let code = libssh2_sftp_fstat_ex(handle.pointer, &result, 0)
		attributes = SFTPAttributes(result)
		return code
	}

	func setPermissions(_ permissions: UInt32, ofHandle handle: SSHPointer) -> Int32 {
		var attributes = LIBSSH2_SFTP_ATTRIBUTES()
		attributes.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)
		attributes.permissions = UInt(permissions)
		return libssh2_sftp_fstat_ex(handle.pointer, &attributes, 1)
	}

	func readFolder(_ handle: SSHPointer, name: UnsafeMutableRawBufferPointer, _ attributes: inout SFTPAttributes?) -> Int32 {
		var result = LIBSSH2_SFTP_ATTRIBUTES()
		// libssh2 overwrites the flags for each entry, and the server's flags have only 32 bits.
		result.flags = .max
		let code = libssh2_sftp_readdir_ex(handle.pointer, name.baseAddress?.assumingMemoryBound(to: CChar.self), name.count, nil, 0, &result)
		attributes = result.flags == .max ? nil : SFTPAttributes(result)
		return code
	}

	// MARK: - Items

	func attributes(ofItemAt path: [UInt8], followsLink: Bool, _ attributes: inout SFTPAttributes, on sftp: SSHPointer) -> Int32 {
		var result = LIBSSH2_SFTP_ATTRIBUTES()
		let code = withCharacters(of: path) { libssh2_sftp_stat_ex(sftp.pointer, $0, $1, followsLink ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT, &result) }
		attributes = SFTPAttributes(result)
		return code
	}

	func resolve(_ path: [UInt8], into resolvedPath: UnsafeMutableRawBufferPointer, on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: path) { libssh2_sftp_symlink_ex(sftp.pointer, $0, $1, resolvedPath.baseAddress?.assumingMemoryBound(to: CChar.self), UInt32(resolvedPath.count), LIBSSH2_SFTP_REALPATH) }
	}

	func freeSpace(at path: [UInt8], _ bytes: inout UInt64, on sftp: SSHPointer) -> Int32 {
		var result = LIBSSH2_SFTP_STATVFS()
		let code = withCharacters(of: path) { libssh2_sftp_statvfs(sftp.pointer, $0, Int($1), &result) }
		let product = result.f_bavail.multipliedReportingOverflow(by: result.f_frsize)
		bytes = product.overflow ? .max : product.partialValue
		return code
	}

	func createFolder(at path: [UInt8], permissions: Int, on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: path) { libssh2_sftp_mkdir_ex(sftp.pointer, $0, $1, permissions) }
	}

	func removeFile(at path: [UInt8], on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: path) { libssh2_sftp_unlink_ex(sftp.pointer, $0, $1) }
	}

	func removeFolder(at path: [UInt8], on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: path) { libssh2_sftp_rmdir_ex(sftp.pointer, $0, $1) }
	}

	func rename(_ source: [UInt8], to target: [UInt8], on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: source) { source, sourceLength in
			withCharacters(of: target) { libssh2_sftp_rename_ex(sftp.pointer, source, sourceLength, $0, $1, 0) }
		}
	}

	func replace(_ target: [UInt8], with source: [UInt8], on sftp: SSHPointer) -> Int32 {
		return withCharacters(of: source) { source, sourceLength in
			withCharacters(of: target) { libssh2_sftp_posix_rename_ex(sftp.pointer, source, Int(sourceLength), $0, Int($1)) }
		}
	}

	private func withCharacters<T>(of path: [UInt8], _ body: (UnsafePointer<CChar>?, UInt32) -> T) -> T {
		return path.withUnsafeBytes { body($0.baseAddress?.assumingMemoryBound(to: CChar.self), UInt32($0.count)) }
	}
}

private extension SSHPointer {
	init?(_ pointer: OpaquePointer?) {
		guard let pointer else {
			return nil
		}
		self.init(bitPattern: Int(bitPattern: pointer))
	}

	var pointer: OpaquePointer? {
		return OpaquePointer(bitPattern: bitPattern)
	}
}

private extension SFTPAttributes {
	init(_ attributes: LIBSSH2_SFTP_ATTRIBUTES) {
		func has(_ flag: Int32) -> Bool {
			return attributes.flags & UInt(flag) != 0
		}
		self.init(
			size: has(LIBSSH2_SFTP_ATTR_SIZE) ? attributes.filesize : nil,
			permissions: has(LIBSSH2_SFTP_ATTR_PERMISSIONS) ? UInt32(truncatingIfNeeded: attributes.permissions) : nil,
			modificationTime: has(LIBSSH2_SFTP_ATTR_ACMODTIME) ? UInt32(truncatingIfNeeded: attributes.mtime) : nil
		)
	}
}
