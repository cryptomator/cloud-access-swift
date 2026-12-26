//
//  SFTPUploadTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CLibSSH2
import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension UnitTests {
	final class SFTPUploadTests {
		private static let temporaryPrefix = "/home/.cryptomator-upload-"
		private let temporaryDirectoryURL: URL
		private let localURL: URL

		init() throws {
			self.temporaryDirectoryURL = try makeTemporaryDirectory()
			self.localURL = try makeLocalFile(in: temporaryDirectoryURL, content: "new content")
		}

		deinit {
			removeItemRecordingFailure(at: temporaryDirectoryURL)
		}

		private func upload(to path: String = "/file", replaceExisting: Bool = true, progress: Progress? = nil, on server: SFTPServerFake) async throws -> CloudItemMetadata {
			return try await server.makeProvider().uploadFile(from: localURL, to: CloudPath(path), replaceExisting: replaceExisting, progress: progress, onTaskCreation: nil)
		}

		private func startUpload(on server: SFTPServerFake) throws -> Task<CloudItemMetadata, Error> {
			let provider = try server.makeProvider()
			return Task { [localURL] in
				try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: true, progress: nil, onTaskCreation: nil)
			}
		}

		private func makeServer(supportsReplace: Bool = true, oldContent: String? = "old") -> SFTPServerFake {
			return SFTPServerFake {
				$0.supportsReplace = supportsReplace
				if let oldContent {
					$0.files.addFile("/home/file", oldContent, time: 500)
				}
			}
		}

		// MARK: - Without a Failure

		@Test
		func newFile() async throws {
			let server = makeServer(oldContent: nil)
			let progress = Progress()
			let fraction = OSAllocatedUnfairLock(initialState: 0.0)
			server.fail("synchronize", .otherClient { _ in fraction.withLock { $0 = progress.fractionCompleted } })
			let metadata = try await upload(replaceExisting: false, progress: progress, on: server)
			#expect(fraction.withLock { $0 } == 0.999)
			#expect(metadata == CloudItemMetadata(name: "file", cloudPath: CloudPath("/file"), itemType: .file, lastModifiedDate: Date(timeIntervalSince1970: 1000), size: 11))
			#expect(server.files.content("/home/file") == "new content")
			#expect(progress.isFinished)
			#expect(server.operationLog(ofConnection: 1) == ["lstat /home/file", "create /home/TEMP", "write /home/TEMP", "synchronize /home/TEMP", "attributes /home/TEMP", "close /home/TEMP", "rename /home/TEMP /home/file"])
		}

		@Test
		func replacementInOneStepKeepsThePermissions() async throws {
			let server = makeServer()
			server.withState { $0.files.nodes[Array("/home/file".utf8)]?.permissions = 0o640 }
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.nodes[Array("/home/file".utf8)]?.permissions == 0o640)
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.log(startingWith: "replace") == ["replace /home/TEMP /home/file"])
			#expect(server.log(startingWith: "rename").isEmpty)
		}

		/// The new content must not be readable for somebody who couldn't read the old one, not even until the permissions are set.
		@Test(arguments: [false, true])
		func permissionsOfAPrivateFile(areRefused: Bool) async throws {
			let server = makeServer()
			server.withState { $0.files.nodes[Array("/home/file".utf8)]?.permissions = 0o4700 }
			if areRefused {
				server.fail("setPermissions", .refuse(3))
			}
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.nodes[Array("/home/file".utf8)]?.permissions == 0o700)
		}

		@Test
		func replacementBySwap() async throws {
			let server = makeServer(supportsReplace: false)
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.log(startingWith: "rename") == ["rename /home/TEMP /home/file", "rename /home/file /home/TEMP", "rename /home/TEMP /home/file"])
		}

		/// A rename would replace the link instead of the file.
		@Test
		func uploadToALinkReplacesItsTarget() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/target", "old")
				$0.files.addLink("/home/link", to: "folder/target")
			}
			let metadata = try await upload(to: "/link", on: server)
			#expect(metadata.cloudPath == CloudPath("/link"))
			#expect(server.files.content("/home/folder/target") == "new content")
			#expect(server.files.paths() == ["/home/folder", "/home/folder/target", "/home/link"])
		}

		@Test
		func takenTargets() async {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
				$0.files.addLink("/home/dead-link", to: "missing")
			}
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/file", replaceExisting: false, on: server) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/folder", on: server) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/dead-link", on: server) }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await upload(to: "/missing/file", on: server) }
			#expect(server.files.paths() == ["/home/dead-link", "/home/file", "/home/folder"])
		}

		@Test(arguments: [UInt32(3), 8])
		func serverThatDoesNotSynchronize(status: UInt32) async throws {
			let server = makeServer()
			server.withState { $0.synchronizeStatus = status }
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
		}

		/// Only these requests show whether the server could write the content to its disk.
		@Test(arguments: ["synchronize", "close"])
		func contentThatTheServerCannotStoreKeepsTheOldFile(request: String) async {
			let server = makeServer()
			server.fail("\(request) /home", .refuse(4))
			await #expect(throws: SFTPError.status(4)) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The status means a missing folder only for a request on a path.
		@Test(arguments: ["write", "synchronize"])
		func invalidHandleIsNoMissingFolder(request: String) async {
			let server = makeServer()
			server.fail("\(request) /home", .refuse(2))
			await #expect(throws: SFTPError.status(2)) { try await upload(on: server) }
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func localFileThatGrowsIsNotUploaded() async throws {
			let server = makeServer()
			let provider = try server.makeProvider()
			let localURL = try makeLocalFile(in: temporaryDirectoryURL, data: Data(count: 200_000))
			server.fail("write", .otherClient { _ in
				guard let file = try? FileHandle(forWritingTo: localURL) else {
					return
				}
				_ = try? file.seekToEnd()
				try? file.write(contentsOf: Data(count: 10))
				try? file.close()
			})
			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: true) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func missingAttributes() async throws {
			let server = makeServer()
			server.withState { $0.reportsDate = false }
			let metadata = try await upload(on: server)
			#expect(metadata.lastModifiedDate == nil)
			server.withState { $0.reportsSize = false }
			await #expect(throws: SFTPError.protocolError(code: -31)) { try await upload(on: server) }
			#expect(server.files.paths() == ["/home/file"])
		}

		// MARK: - Before the Commit

		@Test(arguments: ["create", "write", "synchronize", "attributes", "close"], [SFTPFault.cutBefore, .cutAfter])
		func lossBeforeTheCommitKeepsTheOldFile(request: String, fault: SFTPFault) async {
			let server = makeServer()
			server.fail("\(request) /home", fault)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.leaks.isEmpty)
		}

		@Test
		func cancellationBeforeTheCommitKeepsTheOldFile() async throws {
			let server = makeServer()
			server.fail("close", .hold)
			let task = try startUpload(on: server)
			await server.waitForRequests("close", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func cancellationDuringTheLookupSendsNothingMore() async throws {
			let server = makeServer()
			server.fail("lstat /home/file", .hold)
			let task = try startUpload(on: server)
			await server.waitForRequests("lstat /home/file", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.operationLog(ofConnection: 1) == ["lstat /home/file"])
		}

		@Test
		func cancellationDuringTheCommitDoesNotStopIt() async throws {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 2, .hold)
			let task = try startUpload(on: server)
			await server.waitForRequests("rename", count: 2)
			task.cancel()
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: task)
			#expect(server.files.content("/home/file") == "new content")
		}

		@Test(arguments: ["create", "write"])
		func fullDisk(request: String) async {
			let server = makeServer()
			server.fail("\(request) ", .otherClient { $0.isFull = true })
			let progress = Progress()
			await #expect(throws: CloudProviderError.quotaInsufficient) { try await upload(progress: progress, on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
			#expect(!progress.isFinished)
		}

		// MARK: - Loss During the Commit

		@Test(arguments: [(true, "replace"), (false, "rename")])
		func lostReplyToTheLastRename(replaceExisting: Bool, request: String) async throws {
			let server = makeServer(oldContent: replaceExisting ? "old" : nil)
			server.fail(request, .cutAfter)
			_ = try await upload(replaceExisting: replaceExisting, on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.operationLog(ofConnection: 2) == ["lstat /home/TEMP", "lstat /home/file"])
		}

		/// The channel ended, so nobody knows whether the server ran the rename.
		@Test(arguments: [LIBSSH2_ERROR_SOCKET_RECV, LIBSSH2_ERROR_CHANNEL_CLOSED])
		func channelThatEndsDuringTheLastRename(code: Int32) async throws {
			let server = makeServer()
			server.fail("replace", .failAfter(code))
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.connectionCount == 1)
		}

		/// After the loss, the upload only looks, because the lost rename can still be running, and because every change could overwrite a newer file.
		@Test(arguments: [SFTPFault.cutBefore, .runAfterReconnect])
		func lostRenameIsNotSentAgain(fault: SFTPFault) async {
			let server = makeServer()
			let progress = Progress()
			server.fail("replace", fault)
			server.fail("lstat \(SFTPUploadTests.temporaryPrefix)", .otherClient { $0.addFile("/home/file", "newer") })
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(progress: progress, on: server) }
			#expect(server.files.content("/home/file") == "newer")
			#expect(server.operationLog(ofConnection: 2) == ["lstat /home/TEMP", "lstat /home/file"])
			#expect(server.connectionCount == 2)
			#expect(!progress.isFinished)
		}

		@Test
		func oldFileThatLooksLikeTheNewOneProvesNothing() async {
			let server = makeServer(oldContent: nil)
			server.withState { $0.files.addFile("/home/file", "old content") }
			server.fail("replace", .cutBefore)
			// Another client deletes the temporary file, so that only the target's attributes are left to judge by.
			server.fail("lstat \(SFTPUploadTests.temporaryPrefix)", .otherClient { $0.removeTemporaryFiles() })
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old content")
		}

		@Test
		func temporaryFileDeletedByAnotherClientProvesNothing() async {
			let server = makeServer()
			server.fail("replace", .cutBefore)
			server.fail("lstat \(SFTPUploadTests.temporaryPrefix)", .otherClient { $0.removeTemporaryFiles() })
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
		}

		/// The server has given the file its new name, but not yet removed the old one.
		@Test
		func renameThatIsStillRunningProvesNothing() async {
			let server = makeServer(oldContent: nil)
			server.withState { $0.delaysLateActions = true }
			server.fail("rename", .cutInMiddleOfRename)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(replaceExisting: false, on: server) }
			#expect(server.files.paths() == ["/home/TEMP", "/home/file"])
			server.finishLateActions()
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.files.content("/home/file") == "new content")
		}

		@Test
		func lossDuringTheSwapKeepsBothVersions() async throws {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 3, .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(on: server) }
			#expect(server.files.paths() == ["/home/TEMP", "/home/TEMP"])
			#expect(server.files.contents == ["old", "new content"])
			// Repeating the upload fills the name.
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
		}

		@Test(arguments: [SFTPFault.cutBefore, .cutAfter, .refuse(3)])
		func failedDeleteOfTheBackupDoesNotFailTheUpload(fault: SFTPFault) async throws {
			let server = makeServer(supportsReplace: false)
			server.fail("removeFile", fault)
			_ = try await upload(on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.connectionCount == 1)
		}

		// MARK: - Refused Commit

		@Test
		func refusedReplacement() async {
			let server = makeServer()
			server.withState { $0.files.protectedPaths = [Array("/home/file".utf8)] }
			await #expect(throws: SFTPError.status(3)) { try await upload(on: server) }
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.files.content("/home/file") == "old")
		}

		@Test
		func nameTakenByAnotherClientMeanwhile() async {
			let server = makeServer(oldContent: nil)
			server.fail("rename", .otherClient { $0.addFile("/home/file", "other") })
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(replaceExisting: false, on: server) }
			#expect(server.files.content("/home/file") == "other")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The old file at the name isn't in the way of a replacement, so this is no name conflict.
		@Test(arguments: [(true, "replace", 1), (false, "rename", 2)])
		func refusedReplacementIsNoNameConflict(supportsReplace: Bool, request: String, occurrence: Int) async {
			let server = makeServer(supportsReplace: supportsReplace)
			server.fail(request, occurrence: occurrence, .refuse(4))
			await #expect(throws: SFTPError.status(4)) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The lookup that decides about the swap is refused, too, so the first refusal counts.
		@Test
		func refusedLookupBeforeTheSwap() async {
			let server = makeServer(supportsReplace: false)
			server.fail("lstat /home/file", occurrence: 2, .refuse(3))
			await #expect(throws: SFTPError.status(4)) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func refusedSwapPutsTheOldFileBack() async {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 3, .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await upload(on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func swapThatCannotBeUndoneKeepsBothVersions() async {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 3, .refuse(3))
			server.fail("rename", occurrence: 4, .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await upload(on: server) }
			#expect(server.files.contents == ["old", "new content"])
		}

		/// Another client takes the name after the old file was moved aside.
		@Test
		func folderThatTakesTheNameDuringTheSwapKeepsBothVersions() async {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 3, .otherClient { $0.addFolder("/home/file") })
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(on: server) }
			#expect(server.files.contents == ["old", "new content"])
		}

		/// The server refuses everything for a moment, also the lookup that follows the refused undo.
		@Test
		func refusedLookupAfterTheSwapKeepsBothVersions() async {
			let server = makeServer(supportsReplace: false)
			for (request, occurrence, status) in [("rename", 3, UInt32(4)), ("rename", 4, 4), ("lstat /home/file", 3, 3)] {
				server.fail(request, occurrence: occurrence, .refuse(status))
			}
			await #expect(throws: SFTPError.status(4)) { try await upload(on: server) }
			#expect(server.files.contents == ["old", "new content"])
		}

		/// The server has answered that it created nothing.
		@Test
		func refusedCreationLeavesNothingToDelete() async {
			let server = makeServer()
			server.fail("create ", .refuse(4))
			server.fail("lstat /home/file", occurrence: 2, .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(on: server) }
			#expect(server.log(startingWith: "removeFile").isEmpty)
		}

		@Test
		func cancellationDuringARefusedWriteWins() async throws {
			let server = makeServer()
			server.fail("write", .otherClient { $0.isFull = true })
			server.fail("write", .hold)
			let task = try startUpload(on: server)
			await server.waitForRequests("write", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func folderThatAppearsDuringTheSwapIsPutBack() async {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 2, .otherClient {
				$0.remove("/home/file")
				$0.addFolder("/home/file")
				$0.addFile("/home/file/inside")
			})
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(on: server) }
			#expect(server.files.paths() == ["/home/file", "/home/file/inside"])
		}
	}
}
