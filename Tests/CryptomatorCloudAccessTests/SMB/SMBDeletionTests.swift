//
//  SMBDeletionTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct SMBDeletionTests {
		private let server = SMBServerFake(.apple)

		// MARK: - Whole Folders

		@Test(arguments: SMBServerProfile.allCases)
		func folderIsDeletedWithEverythingInIt(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				(0 ..< 250).forEach { tree.addFile("d\\file \($0)") }
				(0 ..< 20).forEach { tree.addFile("d\\folder \($0)\\sub\\file") }
				tree.addFile("d\\\(TemporaryUploadName.make())")
				tree.addFolder("d\\empty")
				tree.addFile("other")
			}

			try await server.makeProvider().deleteFolder(at: CloudPath("/d"))

			#expect(server.paths == ["other"])
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func namedFileIsDeletedLast() async throws {
			server.withTree { tree in
				tree.addFile("d\\last")
				tree.addFile("d\\s\\last")
				(0 ..< 150).forEach { tree.addFile("d\\\($0)") }
			}

			try await server.makeProvider().deleteFolder(at: CloudPath("/d"), deletingLast: "last")

			let marks = server.operations.filter { if case .mark = $0 { true } else { false } }
			#expect(marks.suffix(2) == [.mark("d\\last"), .mark("d")])
			#expect(marks.count == 154)
			#expect(server.paths.isEmpty)
		}

		@Test
		func namedFileStaysIfAnotherItemIsRefused() async {
			server.withTree { tree in
				tree.addFile("d\\last")
				tree.addFile("d\\refused")
				tree.deletionRefusals["d\\refused"] = .accessDenied
			}

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d"), deletingLast: "last") }

			#expect(server.paths == ["d\\", "d\\last", "d\\refused"])
		}

		@Test
		func linksAreDeletedAndNotFollowed() async throws {
			server.withTree { tree in
				tree.addFile("target\\file")
				tree.addLink("d\\link to folder", to: "target")
				tree.addLink("d\\link to file", to: "target\\file")
			}

			try await server.makeProvider().deleteFolder(at: CloudPath("/d"))

			#expect(server.paths == ["target\\", "target\\file"])
		}

		/// Samba shows a link as what it points to and doesn't delete it, whatever it answers.
		@Test
		func linkThatStaysIsNotReportedAsDeleted() async throws {
			let server = SMBServerFake(.samba)
			server.withTree { tree in
				tree.addFile("target\\file")
				tree.addLink("link to folder", to: "target")
				tree.addLink("d\\link to file", to: "target\\file")
			}
			let paths = server.paths
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/link to folder")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/d/link to file")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == paths)
			#expect(server.openPaths.isEmpty)
		}

		/// A listing of Samba leaves such a link out, but it exists.
		@Test
		func linkWithoutTargetIsNotReportedAsMissing() async throws {
			let server = SMBServerFake(.samba)
			server.withTree { _ = $0.addLink("link", to: "none") }
			let provider = try server.makeProvider()

			#expect(try await provider.fetchItemMetadata(at: CloudPath("/link")).itemType == .symlink)
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFolder(at: CloudPath("/link")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/link")) }

			#expect(server.paths == ["link"])
			#expect(server.openPaths.isEmpty)
		}

		/// Samba's answers for a target that is missing, a link that points to itself, and a target below a file.
		@Test(arguments: [SMBStatus.objectNameNotFound, .objectPathNotFound, .notADirectory])
		func openedLinkIsNeverReportedAsMissing(status: SMBStatus) async throws {
			let server = SMBServerFake(.samba)
			server.withTree { _ = $0.addLink("link", to: "none") }
			server.react = { request, _ in [.query("link", .attributeTag), .mark("link")].contains(request.operation) ? .fail(status) : .proceed }
			let provider = try server.makeProvider()

			#expect(try await provider.fetchItemMetadata(at: CloudPath("/link")).itemType == .symlink)
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/link")) }
		}

		/// The other client can take the mark away again.
		@Test
		func deletedLinkThatIsStillOpenThrows() async {
			server.withTree { tree in
				tree.addLink("link", to: "none")
				tree.openForOtherClient("link")
			}

			await #expect(throws: SMBError.status(SMBStatus.deletePending.rawValue)) { try await server.makeProvider().deleteFile(at: CloudPath("/link")) }

			#expect(server.withTree { $0.node(at: "link")?.isMarkedForDeletion } == true)
		}

		/// `..\x` would lead out of the folder.
		@Test
		func unusableNameIsNeverOpened() async {
			server.withTree { tree in
				tree.addFile("x")
				tree.addFile("d\\a")
				tree.addFile("d\\placeholder").name = "..\\x"
			}

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\..\\x", "x"])
			#expect(!server.operations.contains(.open("d\\..\\x")))
		}

		// MARK: - Refusals

		@Test(arguments: [SMBStatus.accessDenied, .cannotDelete, .sharingViolation, .deletePending])
		func refusedItemKeepsItsFoldersOnly(status: SMBStatus) async {
			server.withTree { tree in
				["d\\a", "d\\s\\refused", "d\\s\\b", "d\\t\\c"].forEach { tree.addFile($0) }
				tree.deletionRefusals["d\\s\\refused"] = status
			}

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\s\\", "d\\s\\refused"])
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func refusedFileOrFolderItselfThrowsDeletionIncomplete() async throws {
			server.withTree { tree in
				tree.addFile("file")
				tree.addFile("folder\\a")
				tree.deletionRefusals = ["file": .accessDenied, "folder": .accessDenied]
			}
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/file")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/folder")) }
			#expect(server.paths == ["file", "folder\\", "folder\\a"])
		}

		/// A share that hides what the user may not access answers like that. The vault would take `itemNotFound` as proof that the item is gone.
		@Test
		func refusalThatLooksLikeMissingItemIsRecognized() async throws {
			server.withTree { tree in
				tree.addFile("file")
				tree.addFile("folder\\a")
				tree.deletionRefusals = ["file": .objectNameNotFound, "folder": .objectNameNotFound]
			}
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/file")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/folder")) }
			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/new")) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.deleteFile(at: CloudPath("/none")) }
			#expect(server.openPaths.isEmpty)
		}

		/// The folder was there when it was opened, so nothing after that is proof that everything in it is gone.
		@Test(arguments: [SMBRequestRecord.Operation.list("d"), .mark("d"), .close("d")])
		func openedFolderIsNeverReportedAsMissing(operation: SMBRequestRecord.Operation) async {
			server.withTree { _ = $0.addFolder("d") }
			server.reactOnce(to: { $0 == operation }, with: { _ in .fail(.objectNameNotFound) })

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }
		}

		@Test(arguments: [SMBRequestRecord.Operation.mark("a"), .close("a")], [SMBStatus.objectNameNotFound, .objectPathNotFound, .notADirectory])
		func openedFileIsNeverReportedAsMissing(operation: SMBRequestRecord.Operation, status: SMBStatus) async {
			server.withTree { _ = $0.addFile("a") }
			server.reactOnce(to: { $0 == operation }, with: { _ in .fail(status) })

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFile(at: CloudPath("/a")) }
		}

		/// Another client writes a file into the folder after it was listed, which must survive.
		@Test
		func itemAddedMeanwhileSurvives() async {
			server.withTree { _ = $0.addFile("d\\a") }
			server.reactOnce(to: { $0 == .mark("d\\a") }, with: { server in
				server.withTree { _ = $0.addFile("d\\new") }
				return .proceed
			})

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\new"])
		}

		@Test
		func itemThatIsGoneMeanwhileCountsAsDeleted() async throws {
			server.withTree { tree in ["d\\a", "d\\b", "d\\s\\c"].forEach { tree.addFile($0) } }
			server.reactOnce(to: { $0 == .mark("d\\a") }, with: { server in
				server.withTree { tree in ["d\\b", "d\\s"].forEach { tree.remove($0) } }
				return .proceed
			})

			try await server.makeProvider().deleteFolder(at: CloudPath("/d"))

			#expect(server.paths.isEmpty)
		}

		@Test
		func itemThatTurnedIntoFolderIsRefused() async {
			server.withTree { _ = $0.addFile("d\\a") }
			server.reactOnce(to: { $0 == .open("d\\a") }, with: { server in
				server.withTree { _ = $0.addFolder("d\\a") }
				return .proceed
			})

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\a\\"])
		}

		/// Otherwise the names below the folder's path could belong to another folder than the one that was listed.
		@Test
		func otherClientCannotReplaceFolderDuringDeletion() async throws {
			server.withTree { tree in ["p\\d\\a", "p\\d\\s\\b", "new\\precious"].forEach { tree.addFile($0) } }
			let changing = SMBOpenOptions(access: [.delete])
			server.react = { request, server in
				guard case .mark("p\\d\\s\\b") = request.operation else {
					return .proceed
				}
				server.withTree { tree in
					for path in ["p\\d", "p\\d\\s"] {
						#expect(throws: SMBFailure.self) { try tree.open(path, changing).get() }
					}
					if let parent = try? tree.open("p", changing).get() {
						#expect(tree.rename(parent, to: "q", replaceExisting: false) == .accessDenied)
						tree.close(parent)
					} else {
						Issue.record("The parent can't be opened")
					}
				}
				return .proceed
			}

			try await server.makeProvider().deleteFolder(at: CloudPath("/p/d"))

			#expect(server.paths == ["new\\", "new\\precious", "p\\"])
		}

		// MARK: - Lost Connections

		@Test
		func lostConnectionStopsDeletion() async {
			server.withTree { tree in ["d\\s\\a", "d\\t\\b"].forEach { tree.addFile($0) } }
			server.reactOnce(to: { $0 == .open("d\\s\\a") }, with: { _ in .cut(applied: false) })

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\s\\", "d\\s\\a", "d\\t\\", "d\\t\\b"])
			#expect(server.connectionCount == 1)
		}

		/// The handles that kept others from replacing the folder are gone with the connection. The names would now belong to the new folder.
		@Test(arguments: ["d\\a", "d\\s\\b", "d\\s"])
		func deletionDoesNotGoOnInReplacedFolderAfterDrop(closedPath: String) async throws {
			server.withTree { tree in ["d\\a", "d\\s\\b", "d\\t\\c"].forEach { tree.addFile($0) } }
			let newPaths = ["d\\", "d\\a", "d\\s\\", "d\\s\\b", "d\\t\\", "d\\t\\c", "d\\t\\precious"]
			server.dropOnce(at: { $0 == .close(closedPath) }, isApplied: true, beforeReconnect: { server in
				server.withTree { tree in
					tree.remove("d")
					newPaths.filter { !$0.hasSuffix("\\") }.forEach { tree.addFile($0) }
				}
			})
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.deleteFolder(at: CloudPath("/d")) }

			#expect(server.connectionCount == 1)
			#expect(try await provider.checkForItemExistence(at: CloudPath("/d")))
			#expect(server.paths == newPaths)
		}

		/// The drop comes when no other file is open, so that the next one would be opened in a new connection.
		@Test
		func fileOfReplacedFolderIsNotDeletedAfterDrop() async throws {
			let batchLength = 100
			let paths = (0 ... batchLength).map { "d\\\($0)" }
			server.withTree { tree in paths.forEach { tree.addFile($0) } }
			let closedCount = OSAllocatedUnfairLock(initialState: 0)
			server.react = { request, server in
				switch request.operation {
				case .close:
					return closedCount.withLock { $0 += 1; return $0 } == batchLength ? .cut(applied: true) : .proceed
				case .negotiate where closedCount.withLock({ $0 }) > 0:
					server.withTree { tree in
						tree.remove("d")
						paths.forEach { tree.addFile($0) }
					}
					return .proceed
				default:
					return .proceed
				}
			}
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.deleteFolder(at: CloudPath("/d")) }

			#expect(try await provider.checkForItemExistence(at: CloudPath("/d")))
			#expect(server.paths.count == paths.count + 1)
		}

		/// The server deletes a marked item when it is closed, and can still fail then.
		@Test
		func refusedCloseThrowsDeletionIncomplete() async throws {
			server.withTree { tree in ["d\\a", "d\\b", "file"].forEach { tree.addFile($0) } }
			server.react = { request, _ in
				[.close("d\\a"), .close("file")].contains(request.operation) ? .fail(.accessDenied) : .proceed
			}
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/d")) }
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFile(at: CloudPath("/file")) }
		}

		@Test
		func lostConnectionAfterRefusalThrowsDeletionIncomplete() async {
			server.withTree { tree in
				tree.addFile("d\\refused")
				tree.addFile("d\\b")
				tree.deletionRefusals["d\\refused"] = .accessDenied
			}
			let gate = Gate()
			server.react = { request, _ in
				switch request.operation {
				case .open("d\\b"):
					return .hold(gate)
				case .mark("d\\b"):
					return .cut(applied: false)
				default:
					return .proceed
				}
			}

			// The other file of the batch goes on once the refusal is on its way.
			server.tamper = { request, reply in
				if request.operation == .open("d\\refused") {
					gate.open()
				}
				return reply
			}

			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }

			#expect(server.paths == ["d\\", "d\\b", "d\\refused"])
		}

		@Test
		func protectionFailureAfterRefusalIsReported() async {
			server.withTree { tree in
				tree.addFile("d\\refused")
				tree.addFile("d\\s\\a")
				tree.deletionRefusals["d\\refused"] = .accessDenied
			}
			server.tamper = { request, reply in request.operation == .open("d\\s\\a") ? TamperCase.unsignedReply.apply(to: reply) : reply }

			await #expect(throws: SMBError.signatureMismatch) { try await server.makeProvider().deleteFolder(at: CloudPath("/d")) }
		}

		/// The mark was confirmed, so the server deletes the file when the connection ends.
		@Test
		func dropAfterConfirmedMarkReturns() async throws {
			server.withTree { _ = $0.addFile("a") }
			server.reactOnce(to: { $0 == .close("a") }, with: { _ in .cut(applied: false) })

			try await server.makeProvider().deleteFile(at: CloudPath("/a"))

			#expect(server.paths.isEmpty)
		}

		// MARK: - Cancellation

		@Test
		func cancelledDeletionStopsBetweenItemsAndKeepsFolder() async throws {
			server.withTree { tree in (0 ..< 100).forEach { tree.addFile("d\\\($0)") } }
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .mark("d\\0") }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.deleteFolder(at: CloudPath("/d")) }) }

			let fileCount = server.paths.count - 1
			#expect(fileCount >= 100 - 2 * 8 && fileCount < 100)
			#expect(server.openPaths.isEmpty)
		}

		/// A refused open is followed by another one, which finds out more.
		@Test(arguments: [SMBStatus.objectNameNotFound, .accessDenied])
		func cancelledDeletionSendsNoSecondOpen(status: SMBStatus) async throws {
			server.withTree { tree in
				tree.addFolder("d")
				tree.deletionRefusals["d"] = status
			}
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .open("d") }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.deleteFolder(at: CloudPath("/d")) }) }

			#expect(server.operations.count { $0 == .open("d") } == 1)
		}

		@Test
		func cancellationAfterRefusalIsNotReportedAsRefusal() async throws {
			server.withTree { tree in
				tree.addFile("d\\refused")
				tree.addFile("d\\s\\a")
				tree.deletionRefusals["d\\refused"] = .accessDenied
			}
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .open("d\\s") }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.deleteFolder(at: CloudPath("/d")) }) }
		}
	}
}
