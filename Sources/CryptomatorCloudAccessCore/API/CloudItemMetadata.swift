//
//  CloudItemMetadata.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 22.04.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public struct CloudItemMetadata: Equatable, Sendable {
	public let name: String
	public let cloudPath: CloudPath
	public let itemType: CloudItemType
	public let lastModifiedDate: Date?
	public let size: Int?

	/**
	 The version of the file, which `CloudUploadMode.replaceVersion(_:)` takes. Metadata lookups, listings and downloads report it. After a download, it is never newer than the downloaded content.

	 It is `nil` for anything but a file, in the metadata that an upload returns, and if the provider can't make an upload depend on the file's version, e.g., on a WebDAV server that reports no strong ETag or an S3 service that isn't known to support conditional writes. It is also `nil` after a download from pCloud if pCloud kept serving another version than the one it reported (see `CloudProvider.downloadFile(from:to:progress:onTaskCreation:)`).
	 */
	public let version: CloudItemVersion?

	/// Whether a listing returned the item as a reference to another item (a Google Drive shortcut, a Microsoft Graph remote item, a link on an SFTP server), or a download reached it through such a reference. A download counts only a reference at the item itself or at the folder that holds it. A vault folder delete skips a listed alias and refuses a dir file downloaded through one. Metadata reads and uploads never set it.
	package let isAlias: Bool

	public init(name: String, cloudPath: CloudPath, itemType: CloudItemType, lastModifiedDate: Date?, size: Int?, version: CloudItemVersion? = nil) {
		self.init(name: name, cloudPath: cloudPath, itemType: itemType, lastModifiedDate: lastModifiedDate, size: size, version: version, isAlias: false)
	}

	package init(name: String, cloudPath: CloudPath, itemType: CloudItemType, lastModifiedDate: Date?, size: Int?, version: CloudItemVersion?, isAlias: Bool) {
		self.name = name
		self.cloudPath = cloudPath
		self.itemType = itemType
		self.lastModifiedDate = lastModifiedDate
		self.size = size
		self.version = version
		self.isAlias = isAlias
	}

	package func replacingVersion(with version: CloudItemVersion?) -> CloudItemMetadata {
		return CloudItemMetadata(name: name, cloudPath: cloudPath, itemType: itemType, lastModifiedDate: lastModifiedDate, size: size, version: version, isAlias: isAlias)
	}

	/// Compares the public fields only, so that a value compares equal to one rebuilt from them.
	public static func == (lhs: CloudItemMetadata, rhs: CloudItemMetadata) -> Bool {
		return lhs.name == rhs.name && lhs.cloudPath == rhs.cloudPath && lhs.itemType == rhs.itemType && lhs.lastModifiedDate == rhs.lastModifiedDate && lhs.size == rhs.size && lhs.version == rhs.version
	}
}
