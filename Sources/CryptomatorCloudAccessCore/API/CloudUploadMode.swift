//
//  CloudUploadMode.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 26.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/// What an upload does with a file that already exists at its cloud path.
public enum CloudUploadMode: Equatable, Sendable {
	/// Creates the file and replaces no existing one. See `CloudProvider.uploadFile(from:to:mode:progress:onTaskCreation:)` for an exception of the Microsoft Graph provider.
	case createOnly

	/// Creates the file or replaces an existing one, whatever its version.
	case replace

	/**
	 Replaces the file only if it is still the given version.

	 Pass the `CloudItemMetadata.version` of the metadata that you compared with your local state, not that of a later lookup. Otherwise the upload can overwrite a version that you never saw.

	 If the file is another version or doesn't exist anymore, the upload throws `CloudProviderError.itemAlreadyExists` and neither replaces nor creates the file. It never falls back to `replace`. After that error, fetch the metadata again and compare anew. The file in the cloud can then also be the one that you uploaded, because a request that is repeated after a lost response is refused if its first attempt succeeded.

	 How reliable the check is depends on the provider:
	 - The Box, Dropbox, Google Drive, pCloud and S3 providers let the cloud service check the version when it replaces the file. The Microsoft Graph provider lets the service check it when the upload starts, and the service ends the upload if another client saves the file meanwhile. With all of them, a version that is saved during the upload is kept.
	 - The WebDAV provider also leaves the check to the server, so a version that is saved during the upload is kept only if the server supports conditional uploads (`If-Match`).
	 - The SMB, SFTP and local file system providers compare the file's size and dates right before they replace it. This check is weaker, because a change between the comparison and the replacement goes unnoticed. On SFTP and the local file system, so does a change that keeps the size and the modification date. On the local file system, only writers that use file coordination are kept from changing the file in between.

	 If the file is deleted after the provider last looked it up but before the upload is complete, the pCloud, SMB, SFTP and local file system providers can create it again. So can the WebDAV provider on a server without conditional uploads, and the Microsoft Graph provider if the file is deleted before the transfer starts. Nothing is overwritten then.

	 Through a vault provider, a refused upload can leave a name file behind if the vault shortens the file's name. It holds only the encrypted name.
	 */
	case replaceVersion(CloudItemVersion)
}

package extension CloudUploadMode {
	/// The version that the replaced file must still have, or `nil` if the mode names none.
	var expectedVersion: CloudItemVersion? {
		guard case let .replaceVersion(version) = self else {
			return nil
		}
		return version
	}

	/**
	 Checks that an upload in this mode may write to a path.

	 - Parameter existingItem: The item that a lookup found at the path, or `nil` if it found none.
	 - Throws: `CloudProviderError.itemAlreadyExists` if the upload may not replace the item, or if the mode names a version and there is no item.
	 */
	func checkTarget(_ existingItem: CloudItemMetadata?) throws {
		let isAllowed = switch self {
		case .createOnly:
			existingItem == nil
		case .replace:
			existingItem == nil || existingItem?.itemType == .file
		case let .replaceVersion(version):
			existingItem?.version == version
		}
		guard isAllowed else {
			throw CloudProviderError.itemAlreadyExists
		}
	}
}
