//
//  CloudProviderError.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 23.04.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

public enum CloudProviderError: Error {
	case itemNotFound
	case itemAlreadyExists
	case itemTypeMismatch
	case parentFolderDoesNotExist
	/// Thrown before any request for a cloud path that is relative or has an empty, `.` or `..` component below the root. The library resolves such a path to no item, so the caller has to correct it rather than retry. The local file system, SMB and SFTP providers also throw it for a path that contains a NUL character, which no file name holds. The SMB provider does so too for a path that contains a backslash or a colon, which have a meaning of their own there, or a name of more than 255 UTF-16 code units. The S3, SMB and SFTP providers and a vault provider also throw it for a folder move into the folder's own descendant. S3 would copy the folder's keys into the prefix that it is still listing, and a vault folder would become unreachable from the vault's root. `VaultProvider.moveFolder(from:to:onCommit:)` may find this only after reading the target's ancestors. It isn't `itemNotFound`, because `checkForItemExistence` and the `…IfExisting` helpers would take that for a missing item, although a file system or server would resolve the path to an item that may exist.
	case invalidPath
	case pageTokenInvalid
	case quotaInsufficient
	case unauthorized
	case noInternetConnection
	/// Thrown by `deleteFolder` or `deleteFile` when the cloud refused to delete the item, wholly or in part. The item may still exist, and a later delete can finish it.
	case deletionIncomplete
	/// Thrown by `moveFolder` or `moveFile` once the target is complete and usable, when leftovers remain at the source. Through a vault provider, a folder's leftovers can still refer to the moved folder's directory, so deleting the source, or a folder that contains it, deletes the moved folder's content. `VaultProvider.moveFolder(from:to:onCommit:)` hands out a receipt for such a move, and `VaultProvider.cleanupMoveSource(_:)` deletes that reference once the target is verified.
	case moveCompletedWithSourceRemaining
	/**
	 Thrown by `uploadFile` when a chunk of the opened local file comes up short of the size that the provider measured when the upload started, or when the opened file's length no longer matches that size as it is checked after each chunk. The provider then creates or replaces no file at the cloud path, so retry once the file no longer changes.

	 The S3, Dropbox and Box providers check this for the files that they upload in chunks, and the Microsoft Graph, SMB and SFTP providers for every file. A change after the last check isn't detected, nor is a change that keeps the size, a size change that is reversed between two checks, or a file that is replaced at its path. A provider opens the file once it created its upload session (SMB and SFTP: its temporary file on the server), and the Microsoft Graph provider opens a file that it uploads in one request right before that request. A replacement before then is uploaded if it has the measured size. After then, the upload keeps reading the file it opened.

	 Through a vault provider, the check covers only the ciphertext file that the vault provider writes and uploads, so a change to the cleartext during its encryption isn't detected. For a file whose name the vault shortens (VF6 `.lng`, VF7 and VF8 `.c9s`), the name file is already in the cloud when the upload of the content throws.
	 */
	case uploadSourceSizeMismatch
}
