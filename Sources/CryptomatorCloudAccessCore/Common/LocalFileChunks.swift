//
//  LocalFileChunks.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 29.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// A chunk of an upload's local file, copied into a temporary file that the caller deletes.
struct LocalFileChunk {
	let url: URL
	let length: Int64
}

/**
 Copies the chunks of an upload's local file into temporary files, so that a chunked upload sends exactly the size that `LocalUploadFile` measured.

 A chunk that the file can't fill to its length, or after which the opened file's length differs from the measured size, throws `CloudProviderError.uploadSourceSizeMismatch`, so that the upload stops before sending that chunk and commits nothing. The length is checked after every chunk, so growth and a truncation behind the read position are caught by the first check after them, the final chunk's included.

 Not detected: a change after the final chunk was copied and checked, a change that keeps the size, a size change reversed between two checks, and a replacement of the file at its path, after which the chunks are still read from the file that was opened.

 It reads through one file handle, so it is used within one task.
 */
final class LocalFileChunks {
	private let fileHandle: FileHandle
	private let size: Int64

	/// Opens the file for reading.
	init(_ localFile: LocalUploadFile) throws {
		self.fileHandle = try FileHandle(forReadingFrom: localFile.url)
		self.size = localFile.size
	}

	deinit {
		try? fileHandle.close()
	}

	/**
	 Copies the chunk at the offset into a temporary file, which the caller deletes.

	 - Parameter offset: The offset of the chunk's first byte, below the measured size, or 0 for an empty file, whose chunk is an empty file.
	 - Parameter maxLength: The chunk's length, greater than 0, unless the measured size ends the chunk before.
	 - Parameter onBytes: Gets the bytes of the chunk in the order of the file, in buffers of at most `HTTPClientSupport.temporaryFileBufferLength`. They belong to a chunk that this method may still refuse, so the caller uses them only after it returned.
	 - Returns: The temporary file and the chunk's length, `min(maxLength, size - offset)`.
	 - Throws: `CloudProviderError.uploadSourceSizeMismatch` if the file holds fewer bytes than the chunk needs, or if its length differs from the measured size once the chunk was copied. No temporary file is left behind then.
	 */
	func chunk(at offset: Int64, maxLength: Int64, onBytes: (Data) -> Void = { _ in }) throws -> LocalFileChunk {
		precondition(maxLength > 0 && ((0 ..< size).contains(offset) || offset == 0))
		let length = min(maxLength, size - offset)
		try fileHandle.seek(toOffset: UInt64(offset))
		var copiedLength: Int64 = 0
		let url = try HTTPClientSupport.writeTemporaryFile { chunkHandle in
			while copiedLength < length {
				let readLength = try fileHandle.readChunk(upToCount: Int(min(Int64(HTTPClientSupport.temporaryFileBufferLength), length - copiedLength))) { data in
					try chunkHandle.write(contentsOf: data)
					onBytes(data)
				}
				guard readLength > 0 else {
					break
				}
				copiedLength += Int64(readLength)
			}
			// The next chunk seeks to its own offset, so moving to the end is harmless.
			guard copiedLength == length, try fileHandle.seekToEnd() == UInt64(size) else {
				throw CloudProviderError.uploadSourceSizeMismatch
			}
		}
		return LocalFileChunk(url: url, length: length)
	}
}
