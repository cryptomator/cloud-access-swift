//
//  CloudItemVersion.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 An opaque marker for the version of a file in the cloud. If a file's version differs from an earlier one, the file may have changed in between. Some services derive the version from the content alone, so a file that was changed and then restored has its earlier version again.

 A version is only valid for the cloud path and the account that it was fetched for. Compare it only for equality, and don't store it, because its content depends on the provider and can differ between releases of this library.
 */
public struct CloudItemVersion: Equatable, Sendable {
	package let value: String

	/// Creates a version for a `CloudProvider` of your own. The other providers accept only the versions that they returned.
	public init(_ value: String) {
		self.value = value
	}
}
