//
//  SMBUploadTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	/// The commit of an upload: clearing the mark for deletion, renaming the file, and what happens if either fails.
	final class SMBUploadTests {
		private let tmpDirURL: URL
		private let server = SMBServerFake()
		/// The provider of the last upload. It outlives the assertions, because the end of its connection would close every file that the upload left open.
		private var provider: SMBCloudProvider?

		private var renameCount: Int {
			return server.operations.count { $0.step == .rename }
		}

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Without a Drop

		@Test
		func temporaryFileIsMarkedUntilRename() async throws {
			try await upload(mode: .replace)

			let steps = server.operations.compactMap(\.step)
			#expect(steps == [.create, .mark, .write, .flush, .identify, .unmark, .rename, .close])
			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "new")
		}

		/// The mark is what deletes the file when the process ends, so it has to be there before anything is written.
		@Test
		func dropBeforeCommitLeavesNoTemporaryFile() async {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == .flush }, with: { _ in .cut(applied: true) })

			await expectError(CloudProviderError.noInternetConnection, mode: .replace)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
		}

		@Test
		func refusedMarkFailsUploadBeforeWriting() async {
			server.reactOnce(to: { $0.step == .mark }, with: { _ in .fail(.cannotDelete) })

			await expectError(SMBError.status(SMBStatus.cannotDelete.rawValue), mode: .createOnly)

			#expect(!server.operations.contains { $0.step == .write })
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func nameTakenMeanwhileThrowsAndLeavesNoTemporaryFile() async {
			server.reactOnce(to: { $0.step == .unmark }, with: { server in
				server.withTree { _ = $0.addFile("target", "other") }
				return .proceed
			})

			await expectError(CloudProviderError.itemAlreadyExists, mode: .createOnly)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "other")
			#expect(server.openPaths.isEmpty)
			#expect(renameCount == 1)
		}

		// MARK: - Open Target

		@Test
		func targetThatStaysOpenFailsUploadAfterRetries() async {
			server.withTree { tree in
				tree.addFile("target", "old")
				tree.openForOtherClient("target")
			}
			let sleeps = SleepRecorder()

			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) {
				try await self.upload(mode: .replace) { [server] duration in
					sleeps.sleep(for: duration)
					#expect(server.withTree { tree in tree.root.children.first { $0.name != "target" }?.isMarkedForDeletion } == true)
				}
			}

			#expect(sleeps.durations == [.milliseconds(250), .milliseconds(500), .seconds(1)])
			#expect(renameCount == 4)
			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
			#expect(server.openPaths == ["target"])
		}

		@Test
		func targetThatIsClosedMeanwhileIsReplaced() async throws {
			let server = server
			server.withTree { tree in
				tree.addFile("target", "old")
				tree.openForOtherClient("target")
			}

			try await upload(mode: .replace) { _ in
				server.withTree { tree in tree.node(at: "target")?.handles.forEach(tree.close) }
			}

			#expect(renameCount == 2)
			#expect(server.content(at: "target") == "new")
			#expect(server.paths == ["target"])
		}

		@Test
		func refusedNameIsNotRetriedWithoutReplacing() async {
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .fail(.accessDenied) })

			await expectError(SMBError.status(SMBStatus.accessDenied.rawValue), mode: .createOnly)

			#expect(renameCount == 1)
			#expect(server.paths.isEmpty)
		}

		@Test
		func sharingViolationIsRetriedWhenReplacing() async throws {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .fail(.sharingViolation) })

			try await upload(mode: .replace)

			#expect(renameCount == 2)
			#expect(server.content(at: "target") == "new")
		}

		/// Without the mark, nothing would delete the file if the process ended during the wait.
		@Test
		func refusedNewMarkEndsRetries() async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.reactOnce(to: { $0.step == .mark }, with: { _ in .fail(.cannotDelete) })
				return .fail(.accessDenied)
			})

			await expectError(SMBError.status(SMBStatus.accessDenied.rawValue), mode: .replace)

			#expect(renameCount == 1)
			#expect(server.openPaths.isEmpty)
		}

		// MARK: - Drops During the Commit

		/// The server deletes the marked file with the connection.
		@Test
		func dropBeforeMarkIsClearedThrowsAndKeepsOldFile() async {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == .unmark }, with: { _ in .cut(applied: false) })

			await expectError(CloudProviderError.noInternetConnection, mode: .replace)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
			#expect(renameCount == 0)
		}

		@Test(arguments: [(SMBRequestRecord.Operation.Step.unmark, true, 1), (.rename, false, 2)])
		func dropBeforeRenameIsFinishedOnNewConnection(step: SMBRequestRecord.Operation.Step, isApplied: Bool, expectedRenameCount: Int) async throws {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == step }, with: { _ in .cut(applied: isApplied) })

			try await upload(mode: .replace)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "new")
			#expect(renameCount == expectedRenameCount)
			#expect(server.connectionCount == 2)
		}

		@Test
		func nameTakenDuringReconnectThrowsItemAlreadyExists() async {
			server.dropOnce(at: { $0.step == .unmark }, isApplied: true, beforeReconnect: { server in
				server.withTree { _ = $0.addFile("target", "other") }
			})

			await expectError(CloudProviderError.itemAlreadyExists, mode: .createOnly)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "other")
		}

		@Test(arguments: [CloudUploadMode.createOnly, .replace])
		func dropAfterRenameReturnsIfFileIsInPlace(mode: CloudUploadMode) async throws {
			if mode == .replace {
				server.withTree { _ = $0.addFile("target", "old") }
			}
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			try await upload(mode: mode)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "new")
			#expect(server.openPaths.isEmpty)
			#expect(renameCount == 1)
		}

		/// The number can agree by chance, because file systems reuse numbers.
		@Test(arguments: OtherFileCase.allCases)
		func dropAfterRenameThrowsIfAnotherFileIsInPlace(difference: OtherFileCase) async {
			server.dropOnce(at: { $0.step == .rename }, isApplied: true, beforeReconnect: { server in
				server.withTree { difference.replaceFile(at: "target", in: $0) }
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .replace)

			#expect(server.content(at: "target") == difference.content(insteadOf: "new"))
			#expect(server.openPaths.isEmpty)
		}

		/// The protection fails when the client signs in again, or when it looks at the target.
		@Test(arguments: [SMBRequestRecord.Operation.treeConnect("\\\\fake\\share"), .open("target")])
		func protectionFailureDuringRecoveryIsReported(operation: SMBRequestRecord.Operation) async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.tamper = { request, reply in request.operation == operation ? TamperCase.unsignedReply.apply(to: reply) : reply }
				return .cut(applied: true)
			})

			await expectError(SMBError.signatureMismatch, mode: .createOnly)
		}

		/// The server deleted the uploaded file with its mark, and another client's file got its number, size and date.
		@Test
		func dropBeforeRenameThrowsAlthoughTargetLooksLikeUploadedFile() async {
			server.reactOnce(to: { $0.step == .unmark }, with: { server in
				server.withTree { tree in
					let uploaded = tree.root.children.first
					let node = tree.addFile("target", "xyz")
					node.number = uploaded?.number ?? 0
					node.lastWriteTime = uploaded?.lastWriteTime ?? 0
				}
				return .cut(applied: false)
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .replace)

			#expect(server.content(at: "target") == "xyz")
		}

		/// The temporary name is enough to recognize the file.
		@Test(arguments: [0, UInt64.max])
		func dropBeforeRenameIsFinishedWithoutFileNumbers(number: UInt64) async throws {
			server.withTree { $0.fixedNumber = number }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: false) })

			try await upload(mode: .createOnly)

			#expect(server.paths == ["target"])
			#expect(renameCount == 2)
		}

		@Test(arguments: [0, UInt64.max])
		func dropAfterRenameThrowsIfServerHasNoFileNumbers(number: UInt64) async {
			server.withTree { $0.fixedNumber = number }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			await expectError(CloudProviderError.noInternetConnection, mode: .createOnly)
		}

		@Test
		func secondDropThrows() async {
			server.react = { request, _ in request.operation.step == .rename ? .cut(applied: false) : .proceed }

			await expectError(CloudProviderError.noInternetConnection, mode: .createOnly)

			#expect(renameCount == 2)
			#expect(server.connectionCount == 2)
		}

		@Test
		func failedReconnectThrows() async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.connectError = TCPConnectionError.timedOut
				return .cut(applied: true)
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .createOnly)

			#expect(server.content(at: "target") == "new")
		}

		@Test(arguments: [true, false])
		func reconnectToAnotherServerRecoversNothing(isRenamed: Bool) async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.guid = UUID()
				return .cut(applied: isRenamed)
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .createOnly)

			#expect(renameCount == 1)
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func unidentifiedFileIsClosedAfterReconnect() async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.react = { request, _ in
					if case .query(_, .fileNumber) = request.operation { .fail(.accessDenied) } else { .proceed }
				}
				return .cut(applied: false)
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .createOnly)

			#expect(server.openPaths.isEmpty)
		}

		@Test
		func dropWhileMarkingAgainThrowsAndLeavesNoTemporaryFile() async {
			server.withTree { tree in
				tree.addFile("target", "old")
				tree.openForOtherClient("target")
			}
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.reactOnce(to: { $0.step == .mark }, with: { _ in .cut(applied: true) })
				return .proceed
			})

			await expectError(CloudProviderError.noInternetConnection, mode: .replace)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
		}

		@Test
		func dropAfterConfirmedRenameReturns() async throws {
			server.react = { request, _ in
				if case .close("target") = request.operation { .cut(applied: false) } else { .proceed }
			}

			try await upload(mode: .createOnly)

			#expect(server.content(at: "target") == "new")
		}

		@Test
		func cancellationDuringCommitIsIgnored() async throws {
			let provider = try server.makeProvider()
			let localURL = try makeLocalFile(in: tmpDirURL, content: "new")
			let canceller = TaskCanceller<CloudItemMetadata>()
			server.reactOnce(to: { $0.step == .unmark }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			_ = try await cancellingValue(of: canceller.start { try await provider.uploadFile(from: localURL, to: CloudPath("/target"), mode: .createOnly) })

			#expect(server.paths == ["target"])
		}

		// MARK: - Replacing a Version

		/// The mark deletes the file if the process ends during a look, so every look has to happen while it is set.
		@Test
		func currentVersionIsReplacedAfterLookWhileMarked() async throws {
			let mode = modeForNewTarget()
			server.react = { request, server in
				if request.operation == .open("target"), let temporaryFile = server.withTree({ tree in tree.root.children.first { $0.name != "target" } }) {
					#expect(temporaryFile.isMarkedForDeletion)
				}
				return .proceed
			}
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: false) })

			try await upload(mode: mode)

			#expect(server.content(at: "target") == "new")
			#expect(server.paths == ["target"])
			#expect(renameCount == 2)
			// The first look decides about the transfer, and one precedes each attempt to rename.
			#expect(server.operations.count { $0 == .open("target") } == 3)
		}

		@Test(arguments: TargetChange.allCases)
		func otherVersionIsRefusedBeforeTransfer(change: TargetChange) async {
			let mode = modeForNewTarget()
			change.apply(to: server)

			await expectRefusal(mode: mode, keeping: change)

			#expect(!server.operations.contains { $0.step == .create })
		}

		@Test(arguments: TargetChange.allCases)
		func versionThatChangesDuringTransferIsRefused(change: TargetChange) async {
			let mode = modeForNewTarget()
			server.reactOnce(to: { $0.step == .flush }, with: { server in
				change.apply(to: server)
				return .proceed
			})

			await expectRefusal(mode: mode, keeping: change)

			#expect(renameCount == 0)
		}

		/// The other client has the file open to write it, which is why the server refuses the rename.
		@Test(arguments: TargetChange.allCases)
		func versionThatChangesBeforeRetryIsRefused(change: TargetChange) async {
			let mode = modeForNewTarget()
			server.withTree { _ = $0.openForOtherClient("target") }

			await expectRefusal(mode: mode, keeping: change) { [server] _ in
				server.withTree { tree in tree.node(at: "target")?.handles.forEach(tree.close) }
				change.apply(to: server)
			}

			#expect(renameCount == 1)
		}

		@Test(arguments: TargetChange.allCases, [(SMBRequestRecord.Operation.Step.unmark, true), (.rename, false)])
		func versionThatChangesDuringReconnectIsRefused(change: TargetChange, drop: (step: SMBRequestRecord.Operation.Step, isApplied: Bool)) async {
			let mode = modeForNewTarget()
			server.dropOnce(at: { $0.step == drop.step }, isApplied: drop.isApplied, beforeReconnect: { change.apply(to: $0) })

			await expectRefusal(mode: mode, keeping: change)

			#expect(server.connectionCount == 2)
			#expect(renameCount == (drop.step == .rename ? 1 : 0))
		}

		/// Without the mark, a file that is refused by the look would stay behind.
		@Test
		func refusedMarkAfterReconnectEndsUpload() async {
			let mode = modeForNewTarget()
			server.dropOnce(at: { $0.step == .rename }, isApplied: false, beforeReconnect: { server in
				server.reactOnce(to: { $0.step == .mark }, with: { _ in .fail(.cannotDelete) })
			})

			await expectError(SMBError.status(SMBStatus.cannotDelete.rawValue), mode: mode)

			#expect(renameCount == 1)
			#expect(server.content(at: "target") == "old")
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func cancellationDuringLastLookReplacesNothing() async throws {
			let mode = modeForNewTarget()
			let provider = try server.makeProvider()
			let localURL = try makeLocalFile(in: tmpDirURL, content: "new")
			let canceller = TaskCanceller<CloudItemMetadata>()
			reactToLook(after: .identify) { _ in
				canceller.cancel()
				return .proceed
			}

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.uploadFile(from: localURL, to: CloudPath("/target"), mode: mode) }) }

			withExtendedLifetime(provider) {
				#expect(server.paths == ["target"])
				#expect(server.content(at: "target") == "old")
				#expect(server.openPaths.isEmpty)
				#expect(server.openConnectionCount == 1)
			}
		}

		/// The server deletes the marked file with the connection, also if the look precedes a further attempt.
		@Test(arguments: [(SMBRequestRecord.Operation.Step.identify, 0), (.rename, 1)])
		func dropDuringLookReplacesNothing(step: SMBRequestRecord.Operation.Step, expectedRenameCount: Int) async {
			let mode = modeForNewTarget()
			if step == .rename {
				server.withTree { _ = $0.openForOtherClient("target") }
			}
			reactToLook(after: step) { _ in .cut(applied: false) }

			await expectError(CloudProviderError.noInternetConnection, mode: mode)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
			#expect(renameCount == expectedRenameCount)
		}

		// MARK: - Helpers

		/// Creates the target and returns the mode that replaces only this version of it.
		private func modeForNewTarget() -> CloudUploadMode {
			let version = server.withTree { tree in
				let node = tree.addFile("target", "old")
				return SMBFileVersion(size: 3, lastWriteTime: SMBFileTime(rawValue: node.lastWriteTime), changeTime: SMBFileTime(rawValue: node.changeTime))
			}
			return SMBItem(itemType: .file, fileVersion: version).version.map(CloudUploadMode.replaceVersion) ?? .createOnly
		}

		/// Reacts to the first look at the target after a request of the step.
		private func reactToLook(after step: SMBRequestRecord.Operation.Step, with reaction: @escaping @Sendable (SMBServerFake) -> SMBRequestReaction) {
			server.reactOnce(to: { $0.step == step }, with: { server in
				server.reactOnce(to: { $0 == .open("target") }, with: reaction)
				return .proceed
			})
		}

		/// Expects that the upload is refused, that it leaves the target as the change made it, and that it deletes its temporary file although the connection stays open.
		private func expectRefusal(mode: CloudUploadMode, keeping change: TargetChange, sourceLocation: SourceLocation = #_sourceLocation, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) async {
			await #expect(throws: CloudProviderError.itemAlreadyExists, sourceLocation: sourceLocation) { try await self.upload(mode: mode, sleep: sleep) }
			#expect(server.content(at: "target") == change.expectedContent, sourceLocation: sourceLocation)
			#expect(server.paths == change.expectedPaths, sourceLocation: sourceLocation)
			#expect(server.openPaths.isEmpty, sourceLocation: sourceLocation)
		}

		private func upload(mode: CloudUploadMode, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) async throws {
			let provider = try server.makeProvider(sleep: sleep)
			self.provider = provider
			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "new"), to: CloudPath("/target"), mode: mode)
		}

		private func expectError(_ error: some Error & Equatable, mode: CloudUploadMode, sourceLocation: SourceLocation = #_sourceLocation) async {
			await #expect(throws: error, sourceLocation: sourceLocation) { try await self.upload(mode: mode) }
		}
	}
}

/// What another client does with the file `target`, whose content is `old`.
enum TargetChange: CaseIterable {
	case size
	case modificationTime
	case changeTime
	case deletion
	case replacementByFolder

	var expectedContent: String? {
		switch self {
		case .size:
			return "old\u{2}"
		case .modificationTime, .changeTime:
			return "old"
		case .deletion:
			return nil
		case .replacementByFolder:
			return ""
		}
	}

	var expectedPaths: [String] {
		switch self {
		case .size, .modificationTime, .changeTime:
			return ["target"]
		case .deletion:
			return []
		case .replacementByFolder:
			return ["target\\"]
		}
	}

	func apply(to server: SMBServerFake) {
		server.withTree { tree in
			switch self {
			case .size:
				tree.node(at: "target").map { FileChange.size.apply(to: $0, in: tree) }
			case .modificationTime:
				tree.node(at: "target").map { FileChange.modificationTime.apply(to: $0, in: tree) }
			case .changeTime:
				tree.node(at: "target").map { FileChange.changeTime.apply(to: $0, in: tree) }
			case .deletion:
				tree.remove("target")
			case .replacementByFolder:
				tree.addFolder("target")
			}
		}
	}
}

/// The only thing in which the item of another client differs from the file that it replaces.
enum OtherFileCase: CaseIterable {
	case itemType
	case number
	case size
	case modificationTime

	func replaceFile(at path: String, in tree: SMBTreeFake) {
		guard let old = tree.node(at: path), let oldContent = tree.content(at: path) else {
			Issue.record("There is no file at \(path)")
			return
		}
		let new = self == .itemType ? tree.addFolder(path) : tree.addFile(path, content(insteadOf: oldContent))
		if self != .number {
			new.number = old.number
		}
		if self != .modificationTime {
			new.lastWriteTime = old.lastWriteTime
		}
	}

	func content(insteadOf oldContent: String) -> String {
		return self == .itemType ? "" : String(repeating: "x", count: oldContent.count + (self == .size ? 1 : 0))
	}
}

extension SMBRequestRecord.Operation {
	enum Step {
		case create
		case mark
		case write
		case flush
		case identify
		case unmark
		case rename
		case close
	}

	/// What the request does with the file that is uploaded or the item that is moved or deleted. A close counts only for the `target` of an upload.
	var step: Step? {
		switch self {
		case .createFile:
			return .create
		case .mark:
			return .mark
		case .write:
			return .write
		case .flush:
			return .flush
		case .query(_, .fileNumber):
			return .identify
		case .unmark:
			return .unmark
		case .rename:
			return .rename
		case .close("target"):
			return .close
		default:
			return nil
		}
	}
}
