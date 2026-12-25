//
//  TemporaryNameFile.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Keeps the names of a folder's items in a temporary file, so that the names of a large folder don't stay in memory. The file is deleted when this object is released.

 Each name ends with a NUL, the only character besides the slash that no file name holds.
 */
package final class TemporaryNameFile {
	private let url: URL
	private let file: UnsafeMutablePointer<FILE>
	private var buffer: UnsafeMutablePointer<CChar>?
	private var bufferCapacity = 0

	/// - Parameter body: Passes each name to `append`. `next()` returns the names in the same order.
	package convenience init(writing body: (_ append: (String) throws -> Void) throws -> Void) throws {
		try self.init()
		try body(append)
		try rewindFile()
	}

	/// - Parameter body: Passes each name to `append`, also between suspensions. `next()` returns the names in the same order.
	package convenience init(writing body: (_ append: (String) throws -> Void) async throws -> Void) async throws {
		try self.init()
		try await body(append)
		try rewindFile()
	}

	private init() throws {
		self.url = try ProcessTemporaryDirectory.shared.makeFileURL()
		guard let file = fopen(url.path(percentEncoded: false), "w+x") else {
			throw TemporaryNameFile.lastError()
		}
		self.file = file
	}

	deinit {
		fclose(file)
		free(buffer)
		try? FileManager.default.removeItem(at: url)
	}

	/// Returns the next name, or `nil` after the last one.
	package func next() throws -> String? {
		guard getdelim(&buffer, &bufferCapacity, 0, file) > 0, let buffer else {
			if feof(file) != 0 {
				return nil
			}
			throw TemporaryNameFile.lastError()
		}
		return String(cString: buffer)
	}

	private func append(_ name: String) throws {
		guard fputs(name, file) != EOF, fputc(0, file) != EOF else {
			throw TemporaryNameFile.lastError()
		}
	}

	/// Unlike `rewind`, `fseeko` reports it if writing the buffered names fails.
	private func rewindFile() throws {
		guard fseeko(file, 0, SEEK_SET) == 0 else {
			throw TemporaryNameFile.lastError()
		}
	}

	private static func lastError() -> POSIXError {
		return POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
	}
}
