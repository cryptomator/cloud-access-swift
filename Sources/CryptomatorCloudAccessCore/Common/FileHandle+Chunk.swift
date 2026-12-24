//
//  FileHandle+Chunk.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 24.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

extension FileHandle {
	/**
	 Reads the next bytes of the file and passes them to `body`, unless the file is at its end.

	 The read and `body` run in an autorelease pool of their own, because `read(upToCount:)` returns autoreleased memory. Without it, everything that a loop reads would stay in memory until the caller's pool drains, which can exceed the memory limit of the File Provider extension.

	 - Returns: The number of bytes read, 0 at the end of the file.
	 */
	func readChunk(upToCount count: Int, _ body: (Data) throws -> Void) throws -> Int {
		return try autoreleasepool {
			guard let data = try read(upToCount: count), !data.isEmpty else {
				return 0
			}
			try body(data)
			return data.count
		}
	}
}
