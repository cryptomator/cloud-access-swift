//
//  DropboxContentHash.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 24.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptoKit
import Foundation

enum DropboxContentHash {
	private static let blockLength = 4 * 1024 * 1024

	/// Returns the `content_hash` of a file with this content: the SHA-256 hash of the joined SHA-256 hashes of its 4 MiB blocks.
	static func hash(ofFileAt url: URL) throws -> String {
		let fileHandle = try FileHandle(forReadingFrom: url)
		defer {
			try? fileHandle.close()
		}
		var fileHasher = SHA256()
		var blockHasher = SHA256()
		var hashedBlockLength = 0
		while true {
			try Task.checkCancellation()
			let readLength = try fileHandle.readChunk(upToCount: min(HTTPClientSupport.temporaryFileBufferLength, blockLength - hashedBlockLength)) { data in
				blockHasher.update(data: data)
			}
			guard readLength > 0 else {
				break
			}
			hashedBlockLength += readLength
			if hashedBlockLength == blockLength {
				fileHasher.update(data: Data(blockHasher.finalize()))
				blockHasher = SHA256()
				hashedBlockLength = 0
			}
		}
		if hashedBlockLength > 0 {
			fileHasher.update(data: Data(blockHasher.finalize()))
		}
		return fileHasher.finalize().hexEncodedString()
	}
}
