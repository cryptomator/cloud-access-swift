//
//  TemporaryUploadName.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// The name under which an upload writes a file next to its target, before it renames the file to the target's name.
package enum TemporaryUploadName {
	private static let prefix = ".cryptomator-upload-"

	package static func make() -> String {
		return prefix + UUID().uuidString
	}

	/// Whether `make()` can have made the name. A listing hides only a file with such a name.
	package static func matches(_ name: String) -> Bool {
		guard let suffix = name.removingUTF8Prefix(prefix), let uuid = UUID(uuidString: suffix) else {
			return false
		}
		return suffix.utf8.elementsEqual(uuid.uuidString.utf8)
	}
}
