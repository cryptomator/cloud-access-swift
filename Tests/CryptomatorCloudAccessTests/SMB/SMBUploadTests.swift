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
			try await upload(replaceExisting: true)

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

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: true)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
		}

		@Test
		func refusedMarkFailsUploadBeforeWriting() async {
			server.reactOnce(to: { $0.step == .mark }, with: { _ in .fail(.cannotDelete) })

			await expectError(SMBError.status(SMBStatus.cannotDelete.rawValue), replaceExisting: false)

			#expect(!server.operations.contains { $0.step == .write })
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func nameTakenMeanwhileThrowsAndLeavesNoTemporaryFile() async {
			server.reactOnce(to: { $0.step == .unmark }, with: { server in
				server.withTree { _ = $0.addFile("target", "other") }
				return .proceed
			})

			await expectError(CloudProviderError.itemAlreadyExists, replaceExisting: false)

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
				try await self.upload(replaceExisting: true) { [server] duration in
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

			try await upload(replaceExisting: true) { _ in
				server.withTree { tree in tree.node(at: "target")?.handles.forEach(tree.close) }
			}

			#expect(renameCount == 2)
			#expect(server.content(at: "target") == "new")
			#expect(server.paths == ["target"])
		}

		@Test
		func refusedNameIsNotRetriedWithoutReplacing() async {
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .fail(.accessDenied) })

			await expectError(SMBError.status(SMBStatus.accessDenied.rawValue), replaceExisting: false)

			#expect(renameCount == 1)
			#expect(server.paths.isEmpty)
		}

		@Test
		func sharingViolationIsRetriedWhenReplacing() async throws {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .fail(.sharingViolation) })

			try await upload(replaceExisting: true)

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

			await expectError(SMBError.status(SMBStatus.accessDenied.rawValue), replaceExisting: true)

			#expect(renameCount == 1)
			#expect(server.openPaths.isEmpty)
		}

		// MARK: - Drops During the Commit

		/// The server deletes the marked file with the connection.
		@Test
		func dropBeforeMarkIsClearedThrowsAndKeepsOldFile() async {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == .unmark }, with: { _ in .cut(applied: false) })

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: true)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
			#expect(renameCount == 0)
		}

		@Test(arguments: [(SMBRequestRecord.Operation.Step.unmark, true, 1), (.rename, false, 2)])
		func dropBeforeRenameIsFinishedOnNewConnection(step: SMBRequestRecord.Operation.Step, isApplied: Bool, expectedRenameCount: Int) async throws {
			server.withTree { _ = $0.addFile("target", "old") }
			server.reactOnce(to: { $0.step == step }, with: { _ in .cut(applied: isApplied) })

			try await upload(replaceExisting: true)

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

			await expectError(CloudProviderError.itemAlreadyExists, replaceExisting: false)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "other")
		}

		@Test(arguments: [false, true])
		func dropAfterRenameReturnsIfFileIsInPlace(replaceExisting: Bool) async throws {
			if replaceExisting {
				server.withTree { _ = $0.addFile("target", "old") }
			}
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			try await upload(replaceExisting: replaceExisting)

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

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: true)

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

			await expectError(SMBError.signatureMismatch, replaceExisting: false)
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

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: true)

			#expect(server.content(at: "target") == "xyz")
		}

		/// The temporary name is enough to recognize the file.
		@Test(arguments: [0, UInt64.max])
		func dropBeforeRenameIsFinishedWithoutFileNumbers(number: UInt64) async throws {
			server.withTree { $0.fixedNumber = number }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: false) })

			try await upload(replaceExisting: false)

			#expect(server.paths == ["target"])
			#expect(renameCount == 2)
		}

		@Test(arguments: [0, UInt64.max])
		func dropAfterRenameThrowsIfServerHasNoFileNumbers(number: UInt64) async {
			server.withTree { $0.fixedNumber = number }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: false)
		}

		@Test
		func secondDropThrows() async {
			server.react = { request, _ in request.operation.step == .rename ? .cut(applied: false) : .proceed }

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: false)

			#expect(renameCount == 2)
			#expect(server.connectionCount == 2)
		}

		@Test
		func failedReconnectThrows() async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.connectError = TCPConnectionError.timedOut
				return .cut(applied: true)
			})

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: false)

			#expect(server.content(at: "target") == "new")
		}

		@Test(arguments: [true, false])
		func reconnectToAnotherServerRecoversNothing(isRenamed: Bool) async {
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.guid = UUID()
				return .cut(applied: isRenamed)
			})

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: false)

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

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: false)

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

			await expectError(CloudProviderError.noInternetConnection, replaceExisting: true)

			#expect(server.paths == ["target"])
			#expect(server.content(at: "target") == "old")
		}

		@Test
		func dropAfterConfirmedRenameReturns() async throws {
			server.react = { request, _ in
				if case .close("target") = request.operation { .cut(applied: false) } else { .proceed }
			}

			try await upload(replaceExisting: false)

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

			_ = try await cancellingValue(of: canceller.start { try await provider.uploadFile(from: localURL, to: CloudPath("/target"), replaceExisting: false) })

			#expect(server.paths == ["target"])
		}

		// MARK: - Helpers

		private func upload(replaceExisting: Bool, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) async throws {
			let provider = try server.makeProvider(sleep: sleep)
			self.provider = provider
			_ = try await provider.uploadFile(from: makeLocalFile(in: tmpDirURL, content: "new"), to: CloudPath("/target"), replaceExisting: replaceExisting)
		}

		private func expectError(_ error: some Error & Equatable, replaceExisting: Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
			await #expect(throws: error, sourceLocation: sourceLocation) { try await self.upload(replaceExisting: replaceExisting) }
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
