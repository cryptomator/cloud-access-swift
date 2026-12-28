//
//  CloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Philipp Schmid on 22.04.20.
//  Copyright © 2020 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 A cloud storage service whose files and folders are addressed by cloud paths.

 A provider can be shared between tasks, and its methods don't run on the caller's actor.

 Cancellation is cooperative and has no latency guarantee. Every method checks whether its task is cancelled before it starts and again between its steps, and throws `CancellationError` from the first check that finds the task cancelled. A method that is called from an already cancelled task therefore throws without sending a request, whereas a request or transfer that is already running is not interrupted. Cancellation always surfaces as `CancellationError`, also when the underlying SDK or the system cancelled a request.

 A method doesn't check for cancellation anymore after its commit point:
 - A download commits when it creates the file at the local URL.
 - An upload, a folder creation, a deletion and a move commit with their first remote change after which stopping would break the item, e.g., leave it unreadable or impossible to create again. Without such a change, they commit with their last remote change. From their commit point on, they finish their remaining remote changes even if the task is cancelled.
 - A fetch commits when it returns.

 Remote changes are not rolled back. After a call that threw, a remote item that the call was supposed to create, replace, delete or move may or may not exist. This includes a call that was cancelled, and a call that failed after its commit point because the metadata to return couldn't be read.

 Once a call returned, the provider no longer uses the files of the caller, e.g., the local file of an upload, and it never deletes them.
 */
public protocol CloudProvider: Sendable {
	/**
	 Fetches the metadata for a file or folder.

	 - Parameter cloudPath: The cloud path of the file or folder to fetch metadata.
	 - Returns: The metadata for a file or folder.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the file or folder does not exist at `cloudPath`.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata

	/**
	 Starts fetching the contents of a folder.

	 If the result's `CloudItemList` has a `nextPageToken`, call `fetchItemList()` with the returned `nextPageToken` to retrieve more entries.
	 If on the other hand the end of the list is reached, `nextPageToken` will not be set.

	 - Parameter cloudPath: The cloud path of the folder to fetch item list.
	 - Parameter pageToken: (Optional) The page token returned by your last call to `fetchItemList()`.
	 - Returns: The item list for a folder (at page token if specified). If the lookup of a single item failed, the list can lack that item (see `CloudItemList.hasItemLookupFailures`).
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the folder does not exist at `cloudPath`.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemTypeMismatch` if the cloud provider finds a file instead of a folder at `cloudPath`.
	   - `CloudProviderError.pageTokenInvalid` if the `pageToken` is invalid.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList

	/**
	 Downloads a file.

	 The file is created at `localURL` only after the download and everything that the returned metadata needs succeeded. If this method throws, no item exists at `localURL` unless it existed before.

	 - Parameter cloudPath: The cloud path of the file to download.
	 - Parameter localURL: The local URL of the desired download location.
	 - Parameter progress: (Optional) A fresh `Progress` that the caller owns in order to observe the download. The provider is its exclusive writer and sets its unit counts. It completes only when this method returns, not already when all bytes are transferred. If this method throws, it stays incomplete.
	 - Parameter onTaskCreation: (Optional) Gets called at most once with the suspended `URLSessionDownloadTask`, if the provider downloads the whole file with a single one. The provider awaits the closure before it resumes the task, so the closure must not resume the task. If the calling task is cancelled while the closure runs, the provider never resumes the `URLSessionDownloadTask`. Every provider that transfers over HTTP calls it, also through a vault provider. The local file system, SMB and SFTP providers never do.
	 - Precondition: `localURL` must be a file URL.
	 - Postcondition: The file is stored at `localURL`.
	 - Postcondition: The returned metadata has the item type `.file`, and its `size` property is set to the size of the file stored at `localURL`.
	 - Postcondition: The `lastModifiedDate` property of the returned metadata is the date that `fetchItemMetadata(at:)` reports for the file. It is never newer than the downloaded content, but it can be older if the file changes in the cloud during the download.
	 - Postcondition: The `lastModifiedDate` and `version` properties of the metadata that the pCloud provider returns are `nil` if pCloud kept serving another version of the file than the one it reported. The content can then be outdated, so download the file again before an upload replaces it.
	 - Returns: The metadata of the downloaded file.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the file does not exist at `cloudPath`.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemAlreadyExists` if a file or folder already exists at the `localURL`.
	   - `CloudProviderError.itemTypeMismatch` if the cloud provider finds a folder instead of a file at `cloudPath`.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata

	/**
	 Uploads a file.

	 With `.createOnly` and `.replace` below the root, the Dropbox, S3 and Google Drive providers check after the transfer that the parent folder still exists, because these services also store a file in a folder that another client deletes or moves to the trash meanwhile. If the folder is gone, the upload throws `CloudProviderError.parentFolderDoesNotExist` and tries to delete the uploaded file. The file can stay, e.g., if another client changed it or if it replaced one on Google Drive. It can also stay if the folder holds other items on S3 or, with `.replace`, on Dropbox, or if the folder had no marker object on S3 (see the provider's `uploadFile`). If the check itself fails, the upload throws although the file was stored.

	 - Parameter localURL: The local URL of the file to upload. A symbolic link is followed, so its target is uploaded.
	 - Parameter cloudPath: The cloud path of the desired upload location.
	 - Parameter mode: What to do with a file that already exists at `cloudPath`.
	 - Parameter progress: (Optional) A fresh `Progress` that the caller owns in order to observe the upload. The provider is its exclusive writer and sets its unit counts. It completes only when this method returns, not already when all bytes are transferred. If this method throws, it stays incomplete.
	 - Parameter onTaskCreation: (Optional) Gets called at most once with the suspended `URLSessionUploadTask`, if the provider uploads the whole file with a single one. The provider awaits the closure before it resumes the task, so the closure must not resume the task. If the calling task is cancelled while the closure runs, the provider never resumes the `URLSessionUploadTask`, unless the upload passed its commit point before it created the task. Every provider that transfers over HTTP calls it, also through a vault provider, unless it uploads the file in chunks (see the provider's `uploadFile`). Through a vault provider, the encrypted file's size decides. The local file system, SMB and SFTP providers never do.
	 - Precondition: `localURL` must be a file URL.
	 - Postcondition: The file is stored at `cloudPath`.
	 - Postcondition: The `size` property of the returned metadata is set to the size of the uploaded file in the cloud and must not be `nil`.
	 - Postcondition: The `version` property of the returned metadata is `nil`, because some providers read the metadata after the upload, when another writer may already have replaced the file. Before a later upload with `.replaceVersion`, fetch the metadata and compare it.
	 - Returns: The metadata of the uploaded file.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if no file exists at `localURL`, or if a symbolic link there points to a missing target. The Box and Microsoft Graph providers also throw it if another client deletes the parent folder during the upload, and so does the Google Drive provider if the folder is erased instead of moved to the trash. So this doesn't always concern the local file. The Microsoft Graph provider can throw it for a folder that was deleted before the upload, too. If the folder is deleted while that provider sends the chunks of an upload session, it can throw an error other than a `CloudProviderError` instead. With `.replaceVersion`, all three throw `itemAlreadyExists` in these cases.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemAlreadyExists`, depending on `mode`:
	     - With `.createOnly`, if a file or folder already exists at `cloudPath`. Even then, the Microsoft Graph provider replaces an empty file at `cloudPath` if the uploaded file has more than 5 MiB, because an interrupted upload can leave such an empty file behind (see its `uploadFile`).
	     - With `.replace`, if the cloud provider finds a folder instead of a file at `cloudPath`.
	     - With `.replaceVersion`, if the file at `cloudPath` isn't the given version anymore, or if no file exists there. An earlier attempt of the same upload can be the cause. How reliably each provider notices a change is described at `CloudUploadMode.replaceVersion(_:)`.
	   - `CloudProviderError.itemTypeMismatch` if the local file system finds a folder instead of a file at `localURL` or as the target of a symbolic link there.
	   - `CloudProviderError.quotaInsufficient` if the quota of the cloud provider is insufficient to fulfill the request.
	   - `CloudProviderError.parentFolderDoesNotExist` if the parent folder of `cloudPath` does not exist. With `.replaceVersion`, a provider may throw `itemAlreadyExists` instead. A vault provider can also throw it if another device replaced that folder (see `VaultProvider`).
	   - `CloudProviderError.uploadSourceSizeMismatch` if the provider detects that the local file's size changed during the upload, in which case no file is created or replaced at `cloudPath`. The S3, Dropbox and Box providers check it for the files that they upload in chunks, and the Microsoft Graph, SMB and SFTP providers for every file.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata

	/**
	 Creates a folder.

	 - Parameter cloudPath: The cloud path of the folder to create.
	 - Throws:
	   - `CloudProviderError.itemAlreadyExists` if a file or folder already exists at `cloudPath`.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.parentFolderDoesNotExist` if the parent folder of `cloudPath` does not exist. The Google Drive provider also throws it for a parent folder in the trash, after it created the folder there and tried to delete it again (see its `createFolder`). A vault provider can also throw it if another device replaced that folder (see `VaultProvider`).
	   - `CloudProviderError.itemNotFound` if another client deletes the parent folder meanwhile. The Box and Microsoft Graph providers throw it, and so does the Google Drive provider if the folder is erased instead of moved to the trash. The Microsoft Graph provider can throw it for a folder that was deleted before the call, too.
	   - `CloudProviderError.quotaInsufficient` if the quota of the cloud provider is insufficient to fulfill the request.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func createFolder(at cloudPath: CloudPath) async throws

	/**
	 Deletes a file.

	 - Parameter cloudPath: The cloud path of the file to delete.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the file does not exist at `cloudPath`. A vault provider can also throw it if another device replaced a folder that contains the file, although the new folder can hold a file of the name (see `VaultProvider`).
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemTypeMismatch` if `cloudPath` is the root, which every provider refuses without a request, or if the cloud provider finds a folder instead of a file at `cloudPath`. The Dropbox and WebDAV providers delete an item of the wrong type instead. The local file system provider's check can miss a writer that doesn't use file coordination. A vault provider throws it for an item of the wrong type only where the provider below it sees the wrong type. A VF7 or VF8 item with a shortened name is a folder there whatever its type, so the wrong operation isn't refused for it.
	   - `CloudProviderError.deletionIncomplete` if the cloud refused to delete the file, wholly or in part. A file in a vault can consist of several cloud items. The S3, WebDAV, pCloud, SMB and SFTP providers throw it.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func deleteFile(at cloudPath: CloudPath) async throws

	/**
	 Recursively deletes a folder.

	 - Parameter cloudPath: The cloud path of the folder to delete.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the folder does not exist at `cloudPath`. A vault provider also throws it if the folder or a folder inside it exists but can't be listed, e.g., because a name file is missing, or if another device replaced the folder or one that contains it (see `VaultProvider`). A folder can then still exist at the path.
	   - `CloudProviderError.invalidPath` if `cloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemTypeMismatch` if `cloudPath` is the root, which every provider refuses without a request, or if the cloud provider finds a file instead of a folder at `cloudPath`. The Dropbox and WebDAV providers delete an item of the wrong type instead. The local file system provider's check can miss a writer that doesn't use file coordination. A vault provider refuses a file before deleting anything if the item's metadata reports a file of its name, or, for a VF7 or VF8 item with a shortened name, if the item's folder holds the file's content. Otherwise, e.g., for a VF7 or VF8 file whose name the cloud reports in a different letter case, it throws it only where the provider below it sees the wrong type.
	   - `CloudProviderError.deletionIncomplete` if the cloud refused to delete the folder, wholly or in part. The S3, WebDAV, pCloud, SMB and SFTP providers throw it.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func deleteFolder(at cloudPath: CloudPath) async throws

	/**
	 Moves a file to a different location.

	 - Parameter sourceCloudPath: The cloud path of the file to be moved.
	 - Parameter targetCloudPath: The cloud path of the desired destination.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the file does not exist at `sourceCloudPath`. A vault provider can also throw it if another device replaced a folder that contains the file (see `VaultProvider`).
	   - `CloudProviderError.invalidPath` if `sourceCloudPath` or `targetCloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. No request is sent.
	   - `CloudProviderError.itemTypeMismatch` if `sourceCloudPath` is the root, which every provider refuses without a request, or if the cloud provider finds a folder instead of a file at `sourceCloudPath`. The Dropbox and WebDAV providers move an item of the wrong type instead. The local file system provider's check can miss a writer that doesn't use file coordination. A vault provider throws it for an item of the wrong type only where the provider below it sees the wrong type. A VF7 or VF8 item with a shortened name is a folder there whatever its type, so the wrong operation isn't refused for it. A vault provider on S3 does refuse a move of a shortened folder to another shortened name.
	   - `CloudProviderError.moveCompletedWithSourceRemaining` if the file is complete at `targetCloudPath`, but leftovers remain at `sourceCloudPath`. The S3 provider throws it.
	   - `CloudProviderError.itemAlreadyExists` if a file or folder already exists at `targetCloudPath`. If the source doesn't exist either, a provider may throw this or `itemNotFound`, so this doesn't imply that the source exists. To tell a taken name from an earlier move that already completed, a caller checks the source and the target itself.
	   - `CloudProviderError.parentFolderDoesNotExist` if the parent folder of `targetCloudPath` does not exist. The Google Drive provider also throws it for a parent folder in the trash. A vault provider can also throw it if another device replaced that folder (see `VaultProvider`).
	   - `CloudProviderError.quotaInsufficient` if the quota of the cloud provider is insufficient to fulfill the request.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws

	/**
	 Moves a folder to a different location.

	 - Parameter sourceCloudPath: The cloud path of the folder to be moved.
	 - Parameter targetCloudPath: The cloud path of the desired destination.
	 - Throws:
	   - `CloudProviderError.itemNotFound` if the folder does not exist at `sourceCloudPath`. A vault provider can also throw it if another device replaced a folder that contains the source (see `VaultProvider`).
	   - `CloudProviderError.invalidPath` if `sourceCloudPath` or `targetCloudPath` isn't absolute or has an empty, `.` or `..` component below the root. The local file system and SFTP providers also throw it for a path that contains a NUL character, and the SMB provider for one that contains a NUL character, a backslash or a colon, or a name of more than 255 UTF-16 code units. The S3, SMB and SFTP providers and a vault provider also throw it if `targetCloudPath` lies below `sourceCloudPath`. No request is sent.
	   - `CloudProviderError.itemTypeMismatch` if `sourceCloudPath` is the root, which every provider refuses without a request, or if the cloud provider finds a file instead of a folder at `sourceCloudPath`. The Dropbox and WebDAV providers move an item of the wrong type instead. The local file system provider's check can miss a writer that doesn't use file coordination. A vault provider throws it for an item of the wrong type only where the provider below it sees the wrong type. A VF7 or VF8 item with a shortened name is a folder there whatever its type, so the wrong operation isn't refused for it.
	   - `CloudProviderError.moveCompletedWithSourceRemaining` if the folder is complete at `targetCloudPath`, but leftovers remain at `sourceCloudPath`. The S3 provider throws it. Through a vault provider, the leftovers can still refer to the moved folder's directory, so deleting the source, or a folder that contains it, deletes the moved folder's content.
	   - `CloudProviderError.itemAlreadyExists` if a file or folder already exists at `targetCloudPath`. If the source doesn't exist either, a provider may throw this or `itemNotFound`, so this doesn't imply that the source exists. To tell a taken name from an earlier move that already completed, a caller checks the source and the target itself.
	   - `CloudProviderError.parentFolderDoesNotExist` if the parent folder of `targetCloudPath` does not exist. The Google Drive provider also throws it for a parent folder in the trash. A vault provider can also throw it if another device replaced that folder (see `VaultProvider`).
	   - `CloudProviderError.quotaInsufficient` if the quota of the cloud provider is insufficient to fulfill the request.
	   - `CloudProviderError.unauthorized` if the request lacks valid authentication credentials.
	   - `CloudProviderError.noInternetConnection` if there is no internet connection to handle the request.
	   - `CancellationError` if the task was cancelled, or if the underlying SDK or the system cancelled a request.
	 */
	@concurrent
	func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws
}
