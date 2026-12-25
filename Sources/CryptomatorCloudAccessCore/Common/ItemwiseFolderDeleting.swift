//
//  ItemwiseFolderDeleting.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 A provider that deletes a folder's items one by one, so that a lost connection or the end of the process can leave some of them.

 A vault keeps the name of a shortened item in a file next to its content, and content without a name can't be listed. With the name deleted last, an interrupted delete leaves either both or a folder without content, which listings skip. That doesn't hold for content that another client adds to the folder in that moment, that the server hides from the user, or that another client still has open. An SMB server confirms the deletion of an open file, but keeps it in the folder until that client closes it.

 Conform a provider that sends a request per item. `LocalFileSystemProvider` doesn't conform, because it deletes a folder in one call, which only the end of the process interrupts.
 */
package protocol ItemwiseFolderDeleting: CloudProvider {
	/// Deletes the folder as `deleteFolder(at:)` does, but the file with the given name directly in it only once everything else in the folder is deleted. If something else can't be deleted, the file stays.
	@concurrent
	func deleteFolder(at cloudPath: CloudPath, deletingLast fileName: String) async throws
}
