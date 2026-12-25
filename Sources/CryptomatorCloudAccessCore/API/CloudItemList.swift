//
//  CloudItemList.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 22.04.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public struct CloudItemList: Sendable {
	public let items: [CloudItemMetadata]
	public let nextPageToken: String?

	/**
	 Whether at least one item is missing from `items` because its lookup failed unexpectedly, e.g., with a server error or because its name file is missing.

	 Only a vault provider sets it, because it looks up each item with a shortened name on its own. A caller that takes an unlisted item for a deleted one must not do so if this is `true` for any page of the listing. `false` doesn't mean that the list is complete, because a listing leaves out some items on purpose without setting this, e.g., one whose name is invalid.
	 */
	public let hasItemLookupFailures: Bool

	public init(items: [CloudItemMetadata], nextPageToken: String? = nil, hasItemLookupFailures: Bool = false) {
		self.items = items
		self.nextPageToken = nextPageToken
		self.hasItemLookupFailures = hasItemLookupFailures
	}

	static func + (left: CloudItemList, right: CloudItemList) -> CloudItemList {
		return CloudItemList(items: left.items + right.items, nextPageToken: right.nextPageToken, hasItemLookupFailures: left.hasItemLookupFailures || right.hasItemLookupFailures)
	}
}
