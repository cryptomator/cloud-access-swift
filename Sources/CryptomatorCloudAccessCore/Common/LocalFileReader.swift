//
//  LocalFileReader.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Reads an upload's local file into memory, one buffer after the other, so that the upload sends exactly the size that `LocalUploadFile` measured.

 It detects the same changes of the file as `LocalFileChunks`. It reads through one file handle, so it is used within one task.
 */
package final class LocalFileReader {
	private let localFile: LocalUploadFile
	private let fileHandle: FileHandle
	private var offset: Int64 = 0

	/// Opens the file for reading.
	package init(_ localFile: LocalUploadFile) throws {
		self.localFile = localFile
		self.fileHandle = try FileHandle(forReadingFrom: localFile.url)
	}

	deinit {
		try? fileHandle.close()
	}

	/**
	 Returns the next bytes of the file, or `nil` once the measured size was read.

	 - Parameter maxLength: The number of bytes to return, greater than 0, unless the measured size ends the buffer before.
	 - Throws: `CloudProviderError.uploadSourceSizeMismatch` if the file holds fewer bytes than that, or if its length differs from the measured size.
	 */
	package func next(maxLength: Int) throws -> Data? {
		precondition(maxLength > 0)
		let length = min(Int64(maxLength), localFile.size - offset)
		var buffer = Data()
		try localFile.readRange(at: offset, length: length, from: fileHandle, bufferLength: maxLength) { data in
			if buffer.isEmpty {
				buffer = data
			} else {
				buffer.append(data)
			}
		}
		offset += length
		return buffer.isEmpty ? nil : buffer
	}
}
