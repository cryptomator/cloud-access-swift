//
//  CheckedReadCase.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 28.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
@testable import CryptomatorCloudAccessCore

/// The place of an item that a test reads.
struct ReadLocation {
	let path: String
	/// The responses to the lookups of the folders on the path.
	let folders: [String]
	/// The lookups of the folders and of the item, as the suite describes its requests.
	let lookups: [String]
}

/// A read of an item whose folders and row aren't cached yet.
struct ReadCase {
	let name: String
	let location: ReadLocation
	/// The item that its lookup finds, or `nil` for the suite's own file with the identifier `F`.
	var item: String?
	/// The identifier that the read requests.
	var identifier = "F"
	/// The response to the request for the item's metadata.
	let answer: String
}

extension CloudProvider {
	/// Downloads the file at the path or fetches the item's metadata, because both check whether the item is still at the path.
	func read(_ path: String, isDownload: Bool, to localURL: URL) async throws -> CloudItemMetadata {
		if isDownload {
			return try await downloadFile(from: CloudPath(path), to: localURL, progress: nil, onTaskCreation: nil)
		} else {
			return try await fetchItemMetadata(at: CloudPath(path))
		}
	}
}
