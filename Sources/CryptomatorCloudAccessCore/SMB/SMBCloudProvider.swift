//
//  SMBCloudProvider.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation

/**
 Cloud provider for a share of an SMB server, e.g., of a NAS, with SMB 2 and 3.

 The provider keeps one connection, which it opens with the first request, opens again after it was lost, and closes when the provider is released. After the login, every message is encrypted if the server or the share requires it, and signed otherwise.

 - Transfers run only while the process does, because they don't use `URLSession`. The provider has no variant for background sessions and never calls `onTaskCreation`, so the Files app shows no progress of a transfer.
 - An upload writes a hidden file (`.cryptomator-upload-<UUID>`) next to its target and renames it at the end, so that other clients see either the old or the new file. The file is marked for deletion, so that the server deletes it if the process or the connection ends. It can stay on the server if the server refuses the mark, or if the process or the connection ends while the mark isn't set. The mark isn't set right after the file was created, and from clearing it until the file is renamed or, after a refused renaming, marked again. Listings leave the file out.
 - Samba refuses to replace a file that anyone has open, so such an upload fails after about 2 seconds and leaves the old file as it was. Both tested servers refuse to move a folder while another client has a file in it open.
 - A download restarts once if the file's size, modification time or change time changes meanwhile, and then throws `SMBError.fileChangedDuringDownload`. A change that keeps all three isn't detected.
 - Between the renaming of an upload and its last request, which follows at once, others can't open the new file (`SHARING_VIOLATION`).
 - A link is listed as the server shows it: Samba shows it as the file or folder that it points to, and the server of macOS shows a symbolic link.
 - With the tested servers, deleting or moving a link doesn't affect what it points to. Samba doesn't delete links at all, so deleting one, or a folder that holds one, throws `CloudProviderError.deletionIncomplete`. A server that follows links itself even when it is asked for the link can't be told apart, so deleting a folder there can delete the content of a folder that a link in it points to. Vaults contain no links.

 It was tested with Samba 4.25 and with the file sharing of macOS 27. Windows and the servers of NAS devices are untested.
 */
public final class SMBCloudProvider: CloudProvider, ItemwiseFolderDeleting {
	private let connection: SMBConnection
	private let sleep: @Sendable (Duration) async throws -> Void
	let directoryContentCache: DirectoryContentCache

	/**
	 - Parameter maxPageSize: The maximum number of items on a page of a folder listing. The first page of a listing reads the whole folder, whose items the provider saves on disk and returns page by page.
	 - Throws: An error of the file system or of SQLite if the provider can't create its cache in the temporary folder, e.g., when the disk is full.
	 */
	public convenience init(credential: SMBCredential, maxPageSize: Int = .max) throws {
		try self.init(connection: SMBConnection(credential.shareAddress), maxPageSize: maxPageSize)
	}

	init(connection: SMBConnection, maxPageSize: Int = .max, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
		self.connection = connection
		self.sleep = sleep
		self.directoryContentCache = try DirectoryContentDBCache(in: TemporaryDirectory(), maxPageSize: maxPageSize)
	}

	// MARK: - CloudProvider API

	@concurrent
	public func fetchItemMetadata(at cloudPath: CloudPath) async throws -> CloudItemMetadata {
		try Task.checkCancellation()
		return try await perform("fetchItemMetadata(at: \(cloudPath.path))") {
			try cloudPath.checkResolvable()
			let path = try SMBPath(cloudPath)
			return try await restartingAfterDrop {
				try await connection.fetchItem(at: path).metadata(at: cloudPath)
			}
		}
	}

	@concurrent
	public func fetchItemList(forFolderAt cloudPath: CloudPath, withPageToken pageToken: String?) async throws -> CloudItemList {
		try Task.checkCancellation()
		return try await perform("fetchItemList(forFolderAt: \(cloudPath.path), withPageToken: \(pageToken ?? "nil"))") {
			try cloudPath.checkResolvable()
			let path = try SMBPath(cloudPath)
			if let pageToken {
				return try directoryContentCache.getPage(for: cloudPath, pageToken: pageToken)
			}
			return try await restartingAfterDrop {
				try await directoryContentCache.publishSnapshot(of: cloudPath) { snapshot in
					try await fillCache(snapshot, path: path)
				}
			}
		}
	}

	private func fillCache(_ snapshot: DirectoryContentSnapshot, path: SMBPath) async throws {
		let cloudPath = snapshot.folderEnumerationPath
		try await connection.withOpenItem(at: path, .readTarget) { folder in
			guard folder.itemType == .folder else {
				throw CloudProviderError.itemTypeMismatch
			}
			var index: Int64 = 0
			try await folder.forEachEntry { entry in
				guard let name = entry.name, SMBPath.isUsable(name) else {
					CloudAccessDDLogDebug("SMBCloudProvider: skipping item \(entry.name ?? "without a valid name") in \(cloudPath.path), because no cloud path can name it")
					return
				}
				guard entry.itemType != .file || !TemporaryUploadName.matches(name) else {
					return
				}
				index += 1
				let metadata = SMBItem(itemType: entry.itemType, fileVersion: entry.version).metadata(at: cloudPath.appendingPathComponent(name))
				try directoryContentCache.save(metadata, in: snapshot, index: index)
			}
		}
	}

	@concurrent
	public func downloadFile(from cloudPath: CloudPath, to localURL: URL, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionDownloadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let phases = Progress.phases(of: progress, 999)
		let metadata = try await perform("downloadFile(from: \(cloudPath.path), to: \(localURL))") {
			try cloudPath.checkResolvable()
			let path = try SMBPath(cloudPath)
			return try await DownloadOperation.download(to: localURL, transfer: { stagedFile in
				let counter = SMBTransferProgress(phases[0])
				let version = try await restartingAfterDrop {
					try await downloadUnchangedFile(at: path, to: stagedFile, counter: counter)
				}
				return SMBItem(itemType: .file, fileVersion: version).metadata(at: cloudPath)
			})
		}
		phases.completeTransfer()
		return metadata
	}

	/// Downloads the file, returns the version of its content and starts over once if it changed meanwhile, because other clients, such as Cryptomator on a computer, write files in place.
	private func downloadUnchangedFile(at path: SMBPath, to stagedFile: URL, counter: SMBTransferProgress) async throws -> SMBFileVersion {
		for _ in 0 ..< 2 {
			try Task.checkCancellation()
			if let version = try await download(path, to: stagedFile, counter: counter) {
				return version
			}
		}
		throw SMBError.fileChangedDuringDownload
	}

	/// Returns the version of the downloaded content, or `nil` if the file changed during the download.
	private func download(_ path: SMBPath, to stagedFile: URL, counter: SMBTransferProgress) async throws -> SMBFileVersion? {
		return try await connection.withOpenItem(at: path, .readTarget) { file in
			guard file.itemType == .file else {
				throw CloudProviderError.itemTypeMismatch
			}
			let version = file.version
			counter.start(length: version.size)
			try Data().write(to: stagedFile)
			let fileHandle = try FileHandle(forWritingTo: stagedFile)
			defer { try? fileHandle.close() }
			var offset: UInt64 = 0
			while offset < version.size {
				guard let data = try await file.read(at: offset, maxLength: version.size - offset) else {
					return nil
				}
				try autoreleasepool { try fileHandle.write(contentsOf: data) }
				offset += UInt64(data.count)
				counter.add(data.count)
			}
			return try await file.currentVersion() == version ? version : nil
		}
	}

	/**
	 With `CloudUploadMode.replaceVersion(_:)`, the provider compares the file's size, modification time and change time before the transfer and again right before it renames the uploaded file. SMB has no condition for a renaming, so a change between that last look and the renaming goes unnoticed. Samba refuses the renaming while another client has the file open, so the provider looks again before each further attempt.
	 */
	@concurrent
	public func uploadFile(from localURL: URL, to cloudPath: CloudPath, mode: CloudUploadMode, progress: Progress?, onTaskCreation: (@concurrent @Sendable (URLSessionUploadTask) async -> Void)?) async throws -> CloudItemMetadata {
		precondition(localURL.isFileURL)
		try Task.checkCancellation()
		let phases = Progress.phases(of: progress, 999)
		let metadata = try await perform("uploadFile(from: \(localURL), to: \(cloudPath.path), mode: \(mode))") {
			let localFile = try LocalUploadFile(localURL)
			try cloudPath.checkAsTarget()
			let target = try SMBPath(cloudPath)
			let existing = try await fetchItemIfExisting(at: target)
			switch mode {
			case .createOnly where existing != nil, .replace where existing?.itemType == .folder:
				throw CloudProviderError.itemAlreadyExists
			case let .replaceVersion(version) where existing?.version != version:
				throw CloudProviderError.itemAlreadyExists
			default:
				break
			}
			let counter = SMBTransferProgress(phases[0])
			counter.start(length: UInt64(localFile.size))
			let uploaded = try await SMBUpload(connection: connection, target: target, mode: mode, sleep: sleep).run(from: localFile, counter: counter)
			return CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: .file, lastModifiedDate: uploaded.lastWriteTime.date, size: Int(uploaded.size))
		}
		phases.completeTransfer()
		return metadata
	}

	@concurrent
	public func createFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("createFolder(at: \(cloudPath.path))") {
			try cloudPath.checkAsTarget()
			let path = try SMBPath(cloudPath)
			// It needs no `withoutCancellation`, because the single request that creates the folder runs to its reply once it was sent.
			try await convertingStatuses(.creating) { try await connection.open(path.value, .folderCreation).close() }
		}
	}

	@concurrent
	public func deleteFile(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("deleteFile(at: \(cloudPath.path))") {
			try cloudPath.checkAsSource()
			try await SMBDeletion(connection: connection).deleteFile(at: SMBPath(cloudPath))
		}
	}

	/// Stays cancellable between the items of the folder, because a partly deleted folder can be deleted again.
	@concurrent
	public func deleteFolder(at cloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("deleteFolder(at: \(cloudPath.path))") {
			try cloudPath.checkAsSource()
			try await SMBDeletion(connection: connection).deleteFolder(at: SMBPath(cloudPath))
		}
	}

	@concurrent
	package func deleteFolder(at cloudPath: CloudPath, deletingLast fileName: String) async throws {
		try Task.checkCancellation()
		try await perform("deleteFolder(at: \(cloudPath.path), deletingLast: \(fileName))") {
			try cloudPath.checkAsSource()
			try await SMBDeletion(connection: connection).deleteFolder(at: SMBPath(cloudPath), deletingLast: fileName)
		}
	}

	@concurrent
	public func moveFile(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("moveFile(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))") {
			try sourceCloudPath.checkAsSource()
			try targetCloudPath.checkAsTarget()
			try await moveItem(from: SMBPath(sourceCloudPath), to: SMBPath(targetCloudPath), type: .file)
		}
	}

	@concurrent
	public func moveFolder(from sourceCloudPath: CloudPath, to targetCloudPath: CloudPath) async throws {
		try Task.checkCancellation()
		try await perform("moveFolder(from: \(sourceCloudPath.path), to: \(targetCloudPath.path))") {
			try sourceCloudPath.checkAsSource()
			try targetCloudPath.checkAsTarget()
			let (source, target) = try (SMBPath(sourceCloudPath), SMBPath(targetCloudPath))
			guard !target.isBelow(source) else {
				throw CloudProviderError.invalidPath
			}
			try await moveItem(from: source, to: target, type: .folder)
		}
	}

	// MARK: - Move

	/// Checks the target's parent, then the source, and leaves the target to the server, which refuses a taken name.
	private func moveItem(from source: SMBPath, to target: SMBPath, type: CloudItemType) async throws {
		if let parent = target.parent, try await fetchItemIfExisting(at: parent)?.itemType != .folder {
			throw CloudProviderError.parentFolderDoesNotExist
		}
		try Task.checkCancellation()
		try await connection.withOpenItem(at: source, .changing) { item in
			guard item.itemType.isTaken(byOperationOn: type) else {
				throw CloudProviderError.itemTypeMismatch
			}
			guard source != target else {
				throw CloudProviderError.itemAlreadyExists
			}
			let identity = try await SMBItemIdentity(of: item, version: item.version)
			try Task.checkCancellation()
			try await withoutCancellation {
				do {
					try await convertingStatuses(.creating) {
						try await item.rename(to: target.value, replaceExisting: false)
					}
				} catch let error as SMBConnectionLostError where error.wasSent {
					guard try await self.isMoved(identity, from: source, to: target) else {
						throw error
					}
				}
			}
		}
	}

	/**
	 Whether the item is at the target after the connection was lost during its move. The move isn't repeated, because the item at the source could be another one by now.

	 - Throws: Only the error of a new connection whose messages weren't protected. Anything else that keeps it from being told counts as `false`.
	 */
	private func isMoved(_ identity: SMBItemIdentity, from source: SMBPath, to target: SMBPath) async throws -> Bool {
		guard identity.fileNumber != nil else {
			return false
		}
		do {
			do {
				try await connection.withOpenItem(at: source, .lookup) { _ in }
				return false
			} catch CloudProviderError.itemNotFound {
				// The item is gone, as it is after the move.
			}
			return try await connection.withOpenItem(at: target, .lookup) { try await SMBItemIdentity(of: $0, version: $0.version).isSameItem(as: identity) }
		} catch where error.isProtectionFailure {
			throw error
		} catch {
			CloudAccessDDLogDebug("SMBCloudProvider: can't tell whether \(source.value) was moved: \(error)")
			return false
		}
	}

	// MARK: - Helpers

	/// Logs the operation and converts the errors that it throws.
	private func perform<T>(_ operation: String, _ body: () async throws -> T) async throws -> T {
		return try await performLogged(operation, by: "SMBCloudProvider", convert: convertStandardError, body)
	}

	func convertStandardError(_ error: Error) -> Error {
		switch error {
		case is SMBConnectionLostError, is LocalNetworkAccessDeniedError:
			return CloudProviderError.noInternetConnection
		case let error as SMBSetupError:
			// Never `itemNotFound`. For example, a NAS whose drive isn't mounted would otherwise look like a deleted vault.
			return error.publicError
		default:
			return error
		}
	}

	/// Runs an operation that only reads, and starts it over once if the connection was dropped, but not after a time limit.
	private func restartingAfterDrop<T>(_ body: () async throws -> T) async throws -> T {
		do {
			return try await body()
		} catch let error as SMBConnectionLostError where error.phase == .ready && !error.isTimeLimit {
			CloudAccessDDLogDebug("SMBCloudProvider: starting over after \(error)")
			try Task.checkCancellation()
			return try await body()
		}
	}

	private func fetchItemIfExisting(at path: SMBPath) async throws -> SMBItem? {
		do {
			return try await restartingAfterDrop { try await connection.fetchItem(at: path) }
		} catch CloudProviderError.itemNotFound {
			return nil
		}
	}
}

// MARK: - Items

/// An item as a listing shows it.
struct SMBItem {
	let itemType: CloudItemType
	let fileVersion: SMBFileVersion

	/// The size and both times of a file. The change time also shows a change that keeps the other two. The version is `nil` for anything but a file and if the server doesn't know one of the times.
	var version: CloudItemVersion? {
		let times = [fileVersion.lastWriteTime.rawValue, fileVersion.changeTime.rawValue]
		guard itemType == .file, !times.contains(0) else {
			return nil
		}
		return CloudItemVersion(([fileVersion.size] + times).map(String.init).joined(separator: "-"))
	}

	func metadata(at cloudPath: CloudPath) -> CloudItemMetadata {
		return CloudItemMetadata(name: cloudPath.lastPathComponent, cloudPath: cloudPath, itemType: itemType, lastModifiedDate: fileVersion.lastWriteTime.date, size: itemType == .file ? Int(fileVersion.size) : nil, version: version)
	}
}

extension SMBConnection {
	/// Opens the item, passes it to `body` and closes it again.
	///
	/// - Parameter session: See `open(_:_:in:)`.
	nonisolated func withOpenItem<T>(at path: SMBPath, _ options: SMBOpenOptions, in session: SMBSession? = nil, _ body: (SMBOpenFile) async throws -> T) async throws -> T {
		let item: SMBOpenFile
		do {
			item = try await convertingStatuses(.reading) { try await open(path.value, options, in: session) }
		} catch SMBError.status(SMBStatus.stoppedOnSymlink.rawValue) where !options.createOptions.contains(.openReparsePoint) {
			// The item, or a folder on the way to it, is a link that the server doesn't follow.
			throw CloudProviderError.itemTypeMismatch
		}
		do {
			let value = try await body(item)
			await item.close()
			return value
		} catch {
			await item.close()
			throw error
		}
	}

	/// Returns the item as a listing shows it.
	///
	/// - Parameter session: See `open(_:_:in:)`.
	nonisolated func fetchItem(at path: SMBPath, in session: SMBSession? = nil) async throws -> SMBItem {
		let (item, isFollowed) = try await withOpenItem(at: path, .lookup, in: session) { (SMBItem(itemType: $0.itemType, fileVersion: $0.version), $0.isLink && $0.itemType != .symlink) }
		guard isFollowed else {
			return item
		}
		// The server follows the link itself, so the size and the date are those of the target.
		return try await withOpenItem(at: path, .lookupTarget, in: session) { SMBItem(itemType: $0.itemType, fileVersion: $0.version) }
	}
}

// MARK: - Statuses

/// What a request does, on which the meaning of the server's status depends.
enum SMBOperationKind {
	/// Reading an item, or opening the source of a move.
	case reading
	/// Creating an item, writing its content or giving it a name.
	case creating
	case deleting
}

/// Converts the error statuses that say something about the item. Any other one stays as it is. In particular, `DELETE_PENDING` isn't `itemNotFound`, because the name is still taken and the other client can change its mind.
func convertingStatuses<T>(_ kind: SMBOperationKind, _ body: () async throws -> T) async throws -> T {
	do {
		return try await body()
	} catch let SMBError.status(code) {
		throw convertingStatus(code, kind)
	}
}

func convertingStatus(_ code: UInt32, _ kind: SMBOperationKind) -> any Error {
	let status = SMBStatus(rawValue: code)
	if status.isNotFound {
		return kind == .creating ? CloudProviderError.parentFolderDoesNotExist : CloudProviderError.itemNotFound
	}
	switch (kind, status) {
	case (.creating, .objectNameCollision), (.creating, .fileIsADirectory):
		return CloudProviderError.itemAlreadyExists
	case (.creating, .diskFull), (.creating, .quotaExceeded):
		return CloudProviderError.quotaInsufficient
	case (.deleting, .accessDenied), (.deleting, .cannotDelete), (.deleting, .sharingViolation), (.deleting, .directoryNotEmpty):
		return CloudProviderError.deletionIncomplete
	default:
		return SMBError.status(code)
	}
}

// MARK: - Paths

/// The path of an item below the share, in the spelling of SMB.
struct SMBPath: Equatable, Sendable {
	/// In UTF-16 code units.
	private static let maxNameLength = 255

	/// The path's components, separated by backslashes. The share's top level is empty.
	let value: String

	/// - Throws: `CloudProviderError.invalidPath` for a path with a component that `isUsable(_:)` refuses.
	init(_ cloudPath: CloudPath) throws {
		let components = cloudPath.pathComponents.dropFirst()
		guard components.allSatisfy(SMBPath.isUsable) else {
			throw CloudProviderError.invalidPath
		}
		self.init(value: components.joined(separator: "\\"))
	}

	private init(value: String) {
		self.value = value
	}

	/// The folder that holds the item, or `nil` for one in the share's top level.
	var parent: SMBPath? {
		let components = value.segments(separatedBy: "\\").dropLast()
		return components.isEmpty ? nil : SMBPath(value: components.joined(separator: "\\"))
	}

	/// Returns the path of another item in the same folder.
	func sibling(_ name: String) -> SMBPath {
		return parent?.appending(name) ?? SMBPath(value: name)
	}

	/// - Parameter name: A name that `isUsable(_:)`.
	func appending(_ name: String) -> SMBPath {
		return SMBPath(value: value.isEmpty ? name : value + "\\" + name)
	}

	func isBelow(_ other: SMBPath) -> Bool {
		return value.hasUTF8Prefix(other.value + "\\")
	}

	static func == (lhs: SMBPath, rhs: SMBPath) -> Bool {
		return lhs.value.utf8.elementsEqual(rhs.value.utf8)
	}

	/// Whether the name addresses exactly one item in its folder and isn't longer than file systems allow. A backslash separates folders, a colon addresses a stream of the file before it, and Apple's server accepts a NUL.
	static func isUsable(_ name: String) -> Bool {
		return name.isSinglePathComponent && name.utf16.count <= maxNameLength && !name.unicodeScalars.contains { ["\\", ":", "\0"].contains($0) }
	}
}

// MARK: - Open Options

extension SMBOpenOptions {
	/// Opens the item to read its type, size and date, a link itself instead of its target.
	static let lookup = SMBOpenOptions(access: [.readAttributes, .synchronize])
	static let lookupTarget = SMBOpenOptions(access: [.readAttributes, .synchronize], createOptions: [])
	/// Opens a file or folder to read its content. The server follows a link, or stops at it.
	static let readTarget = SMBOpenOptions(access: [.readData, .readAttributes, .synchronize], createOptions: [])
	/// Opens the item to rename or delete it, a link itself instead of its target.
	static let changing = SMBOpenOptions(access: [.delete, .readAttributes, .synchronize])
	/// Opens a folder to delete it. Until it is closed, no other client can rename, replace or delete the folder or a folder above it, so the names below it stay those of this folder. A share can be set up to ignore that.
	static let folderDeletion = SMBOpenOptions(access: [.delete, .readData, .readAttributes, .synchronize], sharing: [.read, .write])
	static let folderCreation = SMBOpenOptions(access: [.readAttributes, .synchronize], disposition: .create, createOptions: .directory)
}

// MARK: - Progress

/// Counts the bytes that the server confirmed or sent. A transfer that starts over keeps its count, and its new total is that count plus the file's size.
final class SMBTransferProgress {
	private let progress: Progress?

	init(_ progress: Progress?) {
		self.progress = progress
	}

	func start(length: UInt64) {
		guard let progress else {
			return
		}
		let (total, isOverflow) = progress.completedUnitCount.addingReportingOverflow(Int64(clamping: length))
		progress.totalUnitCount = isOverflow ? .max : total
	}

	func add(_ count: Int) {
		progress?.completedUnitCount += Int64(count)
	}
}
