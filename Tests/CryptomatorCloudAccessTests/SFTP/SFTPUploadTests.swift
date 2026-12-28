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

		private func upload(to path: String = "/file", mode: CloudUploadMode = .replace, progress: Progress? = nil, on server: SFTPServerFake) async throws -> CloudItemMetadata {
			return try await server.makeProvider().uploadFile(from: localURL, to: CloudPath(path), mode: mode, progress: progress, onTaskCreation: nil)
		}

		private func startUpload(mode: CloudUploadMode = .replace, on server: SFTPServerFake) throws -> Task<CloudItemMetadata, Error> {
			let provider = try server.makeProvider()
			return Task { [localURL] in
				try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: mode, progress: nil, onTaskCreation: nil)
			}
		}

		/// Returns the mode that replaces only the version of the file that is on the server.
		private func modeForCurrentVersion(on server: SFTPServerFake) throws -> CloudUploadMode {
			return try .replaceVersion(#require(server.files.nodes[Array("/home/file".utf8)]?.attributes.version))
		}

		/// Expects that the upload is refused, that it leaves the other client's change, and that it deletes its temporary file.
		private func expectRefusal(mode: CloudUploadMode, keeping change: OtherVersion, on server: SFTPServerFake, sourceLocation: SourceLocation = #_sourceLocation) async {
			await #expect(throws: CloudProviderError.itemAlreadyExists, sourceLocation: sourceLocation) { try await upload(mode: mode, on: server) }
			#expect(server.files.content("/home/file") == change.content, sourceLocation: sourceLocation)
			#expect(server.files.paths() == (change == .deletion ? [] : ["/home/file"]), sourceLocation: sourceLocation)
			#expect(server.leaks.isEmpty, sourceLocation: sourceLocation)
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
			let metadata = try await upload(mode: .createOnly, progress: progress, on: server)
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
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/file", mode: .createOnly, on: server) }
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
			await #expect(throws: CloudProviderError.uploadSourceSizeMismatch) { try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: .replace) }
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

		@Test(arguments: [false, true])
		func cancellationDuringTheCommitDoesNotStopIt(namesVersion: Bool) async throws {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 2, .hold)
			let task = try startUpload(mode: namesVersion ? modeForCurrentVersion(on: server) : .replace, on: server)
			await server.waitForRequests("rename", count: 2)
			task.cancel()
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: task)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file"])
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

		@Test(arguments: [(CloudUploadMode.replace, "replace"), (.createOnly, "rename")])
		func lostReplyToTheLastRename(mode: CloudUploadMode, request: String) async throws {
			let server = makeServer(oldContent: mode == .replace ? "old" : nil)
			server.fail(request, .cutAfter)
			_ = try await upload(mode: mode, on: server)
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
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(mode: .createOnly, on: server) }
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
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: .createOnly, on: server) }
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

		// MARK: - Replacing a Version

		@Test
		func currentVersionIsReplacedRightAfterALook() async throws {
			let server = makeServer()
			let metadata = try await upload(mode: modeForCurrentVersion(on: server), on: server)
			#expect(metadata.version == nil)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file"])
			#expect(server.operationLog(ofConnection: 1).suffix(3) == ["close /home/TEMP", "lstat /home/file", "replace /home/TEMP /home/file"])
		}

		@Test
		func currentVersionIsReplacedBySwap() async throws {
			let server = makeServer(supportsReplace: false)
			_ = try await upload(mode: modeForCurrentVersion(on: server), on: server)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The link leads to the version that is compared.
		@Test
		func currentVersionIsReplacedThroughALink() async throws {
			let server = makeServer()
			server.withState { $0.files.addLink("/home/link", to: "file") }
			let provider = try server.makeProvider()
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/link")).version)
			_ = try await provider.uploadFile(from: localURL, to: CloudPath("/link"), mode: .replaceVersion(version))
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.files.paths() == ["/home/file", "/home/link"])
		}

		/// Another client redirects or deletes the link, so the caller's path doesn't lead to the compared version anymore, although that is unchanged.
		@Test(arguments: ["other", nil])
		func linkThatChangesDuringTheTransferIsRefused(newTarget: String?) async {
			let server = makeServer()
			server.withState {
				$0.files.addFile("/home/other", "other")
				$0.files.addLink("/home/link", to: "file")
			}
			server.fail("close /home", .otherClient {
				$0.remove("/home/link")
				if let newTarget {
					$0.addLink("/home/link", to: newTarget)
				}
			})
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/link", mode: modeForCurrentVersion(on: server), on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.content("/home/other") == "other")
			#expect(server.files.paths() == ["/home/file"] + (newTarget == nil ? [] : ["/home/link"]) + ["/home/other"])
		}

		/// The link is deleted between the lookup of its target and the request for the target's path.
		@Test(arguments: [false, true])
		func linkThatDisappearsDuringTheLookupCountsAsMissing(namesVersion: Bool) async throws {
			let server = makeServer()
			server.withState { $0.files.addLink("/home/link", to: "file") }
			server.fail("realpath /home/link", .otherClient { $0.remove("/home/link") })
			if namesVersion {
				await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/link", mode: modeForCurrentVersion(on: server), on: server) }
			} else {
				_ = try await upload(to: "/link", on: server)
			}
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.content("/home/link") == (namesVersion ? nil : "new content"))
			#expect(server.files.paths() == ["/home/file"] + (namesVersion ? [] : ["/home/link"]))
		}

		/// Only the folder that the link leads to disappears, e.g., with its drive, during the lookup or during the transfer. The name isn't free then, so nothing may replace the link.
		@Test(arguments: [("realpath /home/link", false), ("realpath /home/link", true), ("close /home/folder", true)])
		func linkWhoseTargetFolderDisappearsStays(request: String, namesVersion: Bool) async throws {
			let server = makeServer()
			server.withState {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/target", "old", time: 500)
				$0.files.addLink("/home/link", to: "folder/target")
			}
			let mode = try namesVersion ? modeForCurrentVersion(on: server) : .replace
			server.fail(request, .otherClient { $0.remove("/home/folder") })
			if namesVersion {
				await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(to: "/link", mode: mode, on: server) }
			} else {
				await #expect(throws: SFTPError.status(SFTPStatus.noSuchFile)) { try await upload(to: "/link", mode: mode, on: server) }
			}
			#expect(server.files.paths() == ["/home/file", "/home/link"])
		}

		@Test(arguments: OtherVersion.allCases)
		func otherVersionIsRefusedBeforeTheTransfer(change: OtherVersion) async throws {
			let server = makeServer()
			let mode = try modeForCurrentVersion(on: server)
			server.withState { change.apply(to: &$0.files) }
			await expectRefusal(mode: mode, keeping: change, on: server)
			#expect(server.log(startingWith: "create").isEmpty)
		}

		@Test(arguments: OtherVersion.allCases, [true, false])
		func versionThatChangesDuringTheTransferIsRefused(change: OtherVersion, supportsReplace: Bool) async throws {
			let server = makeServer(supportsReplace: supportsReplace)
			server.fail("close /home", .otherClient { change.apply(to: &$0) })
			try await expectRefusal(mode: modeForCurrentVersion(on: server), keeping: change, on: server)
			#expect((server.log(startingWith: "rename") + server.log(startingWith: "replace")).isEmpty)
		}

		/// The change happens right before the first rename, which fails, or right before the one that moves the file aside.
		@Test(arguments: [OtherVersion.size, .date], [(1, 1), (2, 3)])
		func versionThatChangesDuringTheSwapIsRefused(change: OtherVersion, rename: (occurrence: Int, expectedCount: Int)) async throws {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: rename.occurrence, .otherClient { change.apply(to: &$0) })
			try await expectRefusal(mode: modeForCurrentVersion(on: server), keeping: change, on: server)
			#expect(server.log(startingWith: "rename").count == rename.expectedCount)
		}

		@Test
		func otherVersionThatCannotBePutBackStays() async {
			let server = makeServer(supportsReplace: false)
			server.fail("rename", occurrence: 2, .otherClient { OtherVersion.size.apply(to: &$0) })
			server.fail("rename", occurrence: 3, .refuse(3))
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await upload(mode: modeForCurrentVersion(on: server), on: server) }
			#expect(server.files.paths() == ["/home/TEMP", "/home/TEMP"])
			#expect(server.files.contents == ["newer", "new content"])
		}

		/// Another operation has the only channel between the transfer and the commit.
		@Test
		func versionThatChangesWhileTheUploadWaitsForItsChannelIsRefused() async throws {
			let server = makeServer()
			server.withState {
				$0.maxChannelCount = 1
				$0.files.addFile("/home/other")
			}
			let provider = try server.makeProvider()
			let mode = try modeForCurrentVersion(on: server)
			server.fail("close /home", .hold)
			server.fail("lstat /home/other", .hold)
			let upload = Task { [localURL] in try await provider.uploadFile(from: localURL, to: CloudPath("/file"), mode: mode) }
			await server.waitForRequests("close", count: 1)
			let lookup = Task { try await provider.fetchItemMetadata(at: CloudPath("/other")) }
			// The waiting lookup makes the connection ask for a second channel.
			await server.waitForRequests("openChannel", count: 2)
			server.releaseHeldAnswers(to: "close")
			await server.waitForRequests("lstat /home/other", count: 1)
			server.withState { OtherVersion.size.apply(to: &$0.files) }
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: lookup)
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await cancellingValue(of: upload) }
			#expect(server.files.content("/home/file") == "newer")
			#expect(server.files.paths() == ["/home/file", "/home/other"])
		}

		@Test
		func cancellationDuringTheLastLookReplacesNothing() async throws {
			let server = makeServer()
			server.fail("lstat /home/file", occurrence: 2, .hold)
			let task = try startUpload(mode: modeForCurrentVersion(on: server), on: server)
			await server.waitForRequests("lstat /home/file", count: 2)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// No rename was sent yet, so deleting the temporary file can't collide with one.
		@Test(arguments: [SFTPFault.cutBefore, .cutAfter, .failAfter(LIBSSH2_ERROR_SOCKET_RECV)])
		func lossDuringTheLastLookReplacesNothing(fault: SFTPFault) async {
			let server = makeServer()
			server.fail("lstat /home/file", occurrence: 2, fault)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await upload(mode: modeForCurrentVersion(on: server), on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		@Test
		func refusedLastLookReplacesNothing() async {
			let server = makeServer()
			server.fail("lstat /home/file", occurrence: 2, .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await upload(mode: modeForCurrentVersion(on: server), on: server) }
			#expect(server.files.content("/home/file") == "old")
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The look for the uploaded file needs a channel, which a cancelled task doesn't get.
		@Test
		func cancelledUploadWithALostReplyToTheLastRenameIsFoundOut() async throws {
			let server = makeServer()
			server.fail("replace", .hold)
			let task = try startUpload(mode: modeForCurrentVersion(on: server), on: server)
			await server.waitForRequests("replace", count: 1)
			task.cancel()
			server.cutConnections()
			_ = try await cancellingValue(of: task)
			#expect(server.files.content("/home/file") == "new content")
			#expect(server.operationLog(ofConnection: 2) == ["lstat /home/TEMP", "lstat /home/file"])
		}
	}
}

/// What another client does with the file `/home/file`, whose content is `old` and whose date is 500.
enum OtherVersion: CaseIterable {
	case size
	case date
	case deletion
	case replacementByFolder

	var content: String? {
		switch self {
		case .size:
			return "newer"
		case .date:
			return "new"
		case .deletion, .replacementByFolder:
			return nil
		}
	}

	func apply(to files: inout SFTPFileSystemFake) {
		files.remove("/home/file")
		switch self {
		case .size:
			files.addFile("/home/file", "newer", time: 500)
		case .date:
			files.addFile("/home/file", "new", time: 501)
		case .deletion:
			break
		case .replacementByFolder:
			files.addFolder("/home/file")
		}
	}
}
