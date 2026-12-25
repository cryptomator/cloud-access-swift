//
//  LocalUploadFile.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 17.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The local file of an upload. A symbolic link is followed, so its target's content is uploaded.
package struct LocalUploadFile: Sendable {
	/// The URL to read from: the caller's URL, or the resolved target if the caller's URL is a symbolic link.
	package let url: URL
	package let size: Int64

	/**
	 - Throws:
	   - `CloudProviderError.itemNotFound` if no item exists at `localURL`, or if a symbolic link there points to a missing target.
	   - `CloudProviderError.itemTypeMismatch` if the item at `localURL`, or the target of a symbolic link there, is no regular file.
	   - `CocoaError(.fileReadNoPermission)` if the item or a folder on its path can't be read.
	   - `POSIXError` for any other failure, e.g., `ELOOP` for a loop of symbolic links.
	 */
	package init(_ localURL: URL) throws {
		var status = stat()
		// `.path` drops a trailing slash, with which `lstat` would follow a symbolic link.
		guard lstat(localURL.path, &status) == 0 else {
			throw LocalUploadFile.error(forErrno: errno)
		}
		if (status.st_mode & S_IFMT) == S_IFLNK {
			guard let resolvedPath = realpath(localURL.path, nil) else {
				throw LocalUploadFile.error(forErrno: errno)
			}
			defer { free(resolvedPath) }
			guard stat(resolvedPath, &status) == 0 else {
				throw LocalUploadFile.error(forErrno: errno)
			}
			self.url = URL(filePath: String(cString: resolvedPath), directoryHint: .notDirectory)
		} else {
			self.url = localURL
		}
		guard (status.st_mode & S_IFMT) == S_IFREG else {
			throw CloudProviderError.itemTypeMismatch
		}
		self.size = status.st_size
	}

	/**
	 Reads a range of the file and then checks that the file still has the measured size.

	 - Parameter fileHandle: The opened file, whose position is anywhere afterwards.
	 - Parameter body: Gets the bytes in the order of the file, in buffers of at most `bufferLength`. This method may still refuse the range that they belong to.
	 - Throws: `CloudProviderError.uploadSourceSizeMismatch` if the file ends within the range, or if its length differs from the measured size.
	 */
	func readRange(at offset: Int64, length: Int64, from fileHandle: FileHandle, bufferLength: Int, _ body: (Data) throws -> Void) throws {
		try fileHandle.seek(toOffset: UInt64(offset))
		var readLength: Int64 = 0
		while readLength < length {
			let bufferLength = try fileHandle.readChunk(upToCount: Int(min(Int64(bufferLength), length - readLength)), body)
			guard bufferLength > 0 else {
				break
			}
			readLength += Int64(bufferLength)
		}
		guard readLength == length, try fileHandle.seekToEnd() == UInt64(size) else {
			throw CloudProviderError.uploadSourceSizeMismatch
		}
	}

	private static func error(forErrno code: Int32) -> Error {
		let posixError = POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
		switch code {
		case ENOENT, ENOTDIR:
			return CloudProviderError.itemNotFound
		case EACCES, EPERM:
			return CocoaError(.fileReadNoPermission, userInfo: [NSUnderlyingErrorKey: posixError])
		default:
			return posixError
		}
	}
}
