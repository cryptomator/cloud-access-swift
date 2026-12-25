//
//  SMBMoveTests.swift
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
	struct SMBMoveTests {
		@Test(arguments: SMBServerProfile.allCases)
		func itemsAreMovedWithTheirContent(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				tree.addFile("file", "content")
				tree.addFile("folder\\child")
				tree.addFolder("target")
			}
			let provider = try server.makeProvider()

			try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/target/file"))
			try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/target/folder"))

			#expect(server.paths == ["target\\", "target\\file", "target\\folder\\", "target\\folder\\child"])
			#expect(server.content(at: "target\\file") == "content")
			#expect(server.openPaths.isEmpty)
		}

		/// A server would replace an empty folder if it were allowed to.
		@Test(arguments: SMBServerProfile.allCases)
		func takenNameIsKept(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				["file", "other", "folder\\child"].forEach { tree.addFile($0) }
				tree.addFolder("empty")
			}
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/empty")) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/other")) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/file")) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.moveFile(from: CloudPath("/none"), to: CloudPath("/none")) }

			#expect(server.paths == ["empty\\", "file", "folder\\", "folder\\child", "other"])
			#expect(!server.operations.contains { if case .rename(_, _, true) = $0 { true } else { false } })
		}

		@Test
		func folderIsNotMovedIntoItself() async throws {
			let server = SMBServerFake()
			server.withTree { tree in ["a\\b\\c", "ab"].forEach { tree.addFolder($0) } }
			let provider = try server.makeProvider()

			await #expect(throws: CloudProviderError.invalidPath) { try await provider.moveFolder(from: CloudPath("/a"), to: CloudPath("/a/b/d")) }
			#expect(server.connectionCount == 0)
			try await provider.moveFolder(from: CloudPath("/a"), to: CloudPath("/ab/a"))
			#expect(server.paths == ["ab\\", "ab\\a\\", "ab\\a\\b\\", "ab\\a\\b\\c\\"])
		}

		@Test
		func folderWithOpenFileIsRefusedAtOnce() async {
			let server = SMBServerFake()
			server.withTree { tree in
				tree.addFile("folder\\child")
				tree.openForOtherClient("folder\\child")
			}

			await #expect(throws: SMBError.status(SMBStatus.accessDenied.rawValue)) { try await server.makeProvider().moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed")) }

			#expect(server.operations.count { $0.step == .rename } == 1)
		}

		@Test
		func movedLinkLeavesTargetAlone() async throws {
			for profile in SMBServerProfile.allCases {
				let server = SMBServerFake(profile)
				server.withTree { tree in
					tree.addFile("file")
					tree.addLink("link", to: "file")
				}

				try await server.makeProvider().moveFile(from: CloudPath("/link"), to: CloudPath("/renamed"))

				#expect(server.paths == ["file", "renamed"])
				#expect(server.withTree { $0.node(at: "renamed")?.kind } == .link)
			}
		}

		@Test
		func cancelledMoveRenamesNothing() async throws {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("a") }
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0.step == .identify }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }) }

			#expect(server.paths == ["a"])
			#expect(server.openPaths.isEmpty)
		}

		// MARK: - Drops

		@Test
		func dropAfterRenameReturnsIfFileIsInPlace() async throws {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("file") }
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			try await server.makeProvider().moveFile(from: CloudPath("/file"), to: CloudPath("/renamed"))

			#expect(server.paths == ["renamed"])
			#expect(server.connectionCount == 2)
			#expect(server.openPaths.isEmpty)
		}

		/// Another client adds a file to the folder before the reconnect, which changes the folder's date.
		@Test
		func dropAfterRenameReturnsIfFolderIsInPlace() async throws {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("folder\\child") }
			server.dropOnce(at: { $0.step == .rename }, isApplied: true, beforeReconnect: { server in
				server.withTree { _ = $0.addFile("renamed\\new") }
			})

			try await server.makeProvider().moveFolder(from: CloudPath("/folder"), to: CloudPath("/renamed"))

			#expect(server.paths == ["renamed\\", "renamed\\child", "renamed\\new"])
			#expect(server.connectionCount == 2)
		}

		@Test(arguments: SMBServerProfile.allCases)
		func dropAfterRenameReturnsIfLinkIsInPlace(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				tree.addFile("file")
				tree.addLink("link", to: "file")
			}
			server.reactOnce(to: { $0.step == .rename }, with: { _ in .cut(applied: true) })

			try await server.makeProvider().moveFile(from: CloudPath("/link"), to: CloudPath("/renamed"))

			#expect(server.paths == ["file", "renamed"])
			#expect(server.connectionCount == 2)
		}

		/// Samba gives both links the number and the type of the folder that they point to.
		@Test
		func dropAfterRenameThrowsIfAnotherLinkToSameFolderIsInPlace() async {
			let server = SMBServerFake(.samba)
			server.withTree { tree in
				tree.addFolder("folder")
				tree.addLink("link", to: "folder")
			}
			server.dropOnce(at: { $0.step == .rename }, isApplied: true, beforeReconnect: { server in
				server.withTree { _ = $0.addLink("renamed", to: "folder") }
			})

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().moveFolder(from: CloudPath("/link"), to: CloudPath("/renamed")) }
		}

		/// Samba looks for the target in every request about an open link.
		@Test
		func linkWithoutTargetStaysOnSamba() async {
			let server = SMBServerFake(.samba)
			server.withTree { _ = $0.addLink("link", to: "none") }

			await #expect(throws: SMBError.status(SMBStatus.objectNameNotFound.rawValue)) { try await server.makeProvider().moveFile(from: CloudPath("/link"), to: CloudPath("/renamed")) }

			#expect(server.paths == ["link"])
			#expect(server.openPaths.isEmpty)
		}

		/// The item at the source is another client's by then and has the number of the moved one, so it must stay where it is.
		@Test
		func dropBeforeRenameThrowsAndMovesNothing() async {
			let server = SMBServerFake()
			server.withTree { $0.fixedNumber = 7 }
			server.withTree { _ = $0.addFile("a", "old") }
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.withTree { _ = $0.addFile("a", "new") }
				return .cut(applied: false)
			})

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }

			#expect(server.paths == ["a"])
			#expect(server.content(at: "a") == "new")
		}

		/// The number can agree by chance, because file systems reuse numbers.
		@Test(arguments: OtherFileCase.allCases)
		func dropAfterRenameThrowsIfAnotherFileIsInPlace(difference: OtherFileCase) async {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("a") }
			server.dropOnce(at: { $0.step == .rename }, isApplied: true, beforeReconnect: { server in
				server.withTree { difference.replaceFile(at: "b", in: $0) }
			})

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }
		}

		@Test(arguments: [DroppedMoveCase.anotherFolder, .noNumber(0), .noNumber(.max), .anotherServer])
		func dropAfterRenameThrowsIfItemIsNotRecognized(testCase: DroppedMoveCase) async {
			let server = SMBServerFake()
			server.withTree { tree in
				if case let .noNumber(value) = testCase {
					tree.fixedNumber = value
				}
				tree.addFolder("a")
			}
			server.dropOnce(at: { $0.step == .rename }, isApplied: true, beforeReconnect: { server in
				switch testCase {
				case .anotherFolder:
					server.withTree { tree in
						tree.remove("b")
						tree.addFolder("b")
					}
				case .noNumber:
					break
				case .anotherServer:
					server.guid = UUID()
				}
			})

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().moveFolder(from: CloudPath("/a"), to: CloudPath("/b")) }
		}

		/// The protection fails when the client signs in again, or when it looks at the target.
		@Test(arguments: [SMBRequestRecord.Operation.treeConnect("\\\\fake\\share"), .open("b")])
		func protectionFailureDuringRecoveryIsReported(operation: SMBRequestRecord.Operation) async {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("a") }
			server.reactOnce(to: { $0.step == .rename }, with: { server in
				server.tamper = { request, reply in request.operation == operation ? TamperCase.unsignedReply.apply(to: reply) : reply }
				return .cut(applied: true)
			})

			await #expect(throws: SMBError.signatureMismatch) { try await server.makeProvider().moveFile(from: CloudPath("/a"), to: CloudPath("/b")) }
		}
	}
}

enum DroppedMoveCase {
	case anotherFolder
	/// The server sends this value for every item, which says that it has no number for it.
	case noNumber(UInt64)
	case anotherServer
}
