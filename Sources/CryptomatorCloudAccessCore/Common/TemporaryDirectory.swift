//
//  TemporaryDirectory.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 22.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Creates a folder in the folder of this process and deletes it when the last owner releases this object.

 SQLite reports a client bug if the files of an open database are deleted. A type that keeps a database in the folder therefore declares this object after the database, because Swift releases stored properties in the order of their declaration. Swift doesn't document that order, so the unit tests check it.
 */
package final class TemporaryDirectory: Sendable {
	/// Lets tests observe the order of the release.
	struct Events: Sendable {
		var willDelete: @Sendable () -> Void = {}
	}

	let url: URL
	private let events: Events

	package convenience init() throws {
		try self.init(events: Events())
	}

	init(events: Events) throws {
		self.url = try ProcessTemporaryDirectory.shared.makeDirectory()
		self.events = events
	}

	deinit {
		events.willDelete()
		try? FileManager.default.removeItem(at: url)
	}
}
