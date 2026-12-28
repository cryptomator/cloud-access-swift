//
//  SMBCloudProviderTests.swift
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
	final class SMBCloudProviderTests {
		private let tmpDirURL: URL

		init() throws {
			self.tmpDirURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: tmpDirURL)
		}

		// MARK: - Contract

		@Test(arguments: SMBServerProfile.allCases, MutationGuardCase.Kind.allCases)
		func refusedMutation(profile: SMBServerProfile, kind: MutationGuardCase.Kind) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				tree.addFile("file.txt")
				tree.addFile("folder\\child")
			}
			let provider = try server.makeProvider()

			await #expect(throws: kind.expected) { try await kind.operation(localURL: makeLocalFile(in: self.tmpDirURL))(provider) }

			#expect(server.paths == ["file.txt", "folder\\", "folder\\child"])
			#expect(server.openPaths.isEmpty)
		}

		@Test
		func refusedPathSendsNothing() async throws {
			let server = SMBServerFake()
			let localURL = try makeLocalFile(in: tmpDirURL)
			let downloadURL = tmpDirURL.appending(component: "download", directoryHint: .notDirectory)
			let paths = try MutationGuardCases.unresolvablePaths() + [CloudPath("/a\\b"), CloudPath("/a:b/c"), CloudPath("/a\0"), CloudPath("/\(String(repeating: "a", count: 256))")]
			let provider = try server.makeProvider()

			for testCase in MutationGuardCases.makeRootCases(localURL: localURL) + MutationGuardCases.makeInvalidPathCases(localURL: localURL, downloadURL: downloadURL, paths: paths) {
				await #expect(throws: testCase.expected, "\(testCase.name)") { try await testCase.operation(provider) }
			}
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFolder(at: .root, deletingLast: "last") }
			for path in paths {
				await #expect(throws: CloudProviderError.invalidPath, "\(path.path)") { try await provider.deleteFolder(at: path, deletingLast: "last") }
			}

			#expect(server.connectionCount == 0)
		}

		/// The connection signs in during an operation, whose item has nothing to do with the answer. Anyone on the way can forge it.
		@Test(arguments: [SMBStatus.accessDenied, .objectNameNotFound, .objectNameCollision], [false, true])
		func refusedSignInIsNoAnswerAboutItem(status: SMBStatus, isNegotiation: Bool) async throws {
			let server = SMBServerFake()
			server.withTree { _ = $0.addFile("folder\\file") }
			server.react = { request, _ in
				switch request.operation {
				case .negotiate where isNegotiation, .sessionSetup where !isNegotiation:
					return .fail(status)
				default:
					return .proceed
				}
			}
			let provider = try server.makeProvider()
			let (folder, file) = (CloudPath("/folder"), CloudPath("/folder/file"))
			let operations: [(String, () async throws -> Void)] = [
				("fetchItemMetadata", { _ = try await provider.fetchItemMetadata(at: file) }),
				("fetchItemList", { _ = try await provider.fetchItemList(forFolderAt: folder, withPageToken: nil) }),
				("createFolder", { try await provider.createFolder(at: CloudPath("/new")) }),
				("deleteFile", { try await provider.deleteFile(at: file) }),
				("deleteFolder", { try await provider.deleteFolder(at: folder) }),
				("moveFile", { try await provider.moveFile(from: file, to: CloudPath("/new")) })
			]

			for (name, operation) in operations {
				await #expect(throws: SMBError.status(status.rawValue), "\(name)") { try await operation() }
			}
		}

		@Test
		func readIsNotRepeatedAfterTimeLimit() async throws {
			let server = SMBServerFake()
			let clock = ManualClock()
			server.withTree { _ = $0.addFile("file") }
			server.react = { request, _ in request.operation == .open("file") ? .ignore(applied: false) : .proceed }
			let provider = try server.makeProvider(clock: clock)
			let fetching = Task { try await provider.fetchItemMetadata(at: CloudPath("/file")) }
			await waitUntil("the request") { server.operations.contains(.open("file")) }
			await clock.waitForSleep(of: .seconds(60))

			clock.advance(by: .seconds(60))

			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: fetching) }
			#expect(server.connectionCount == 1)
		}

		@Test
		func cancelledTaskThrowsCancellationError() async throws {
			let server = SMBServerFake()

			try await assertThrowsCancellationErrorInCancelledTask(server.makeProvider())

			#expect(server.connectionCount == 0)
		}

		@Test
		func folderCreationCancelledDuringLoginCreatesNothing() async throws {
			let server = SMBServerFake()
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { if case .treeConnect = $0 { true } else { false } }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			await #expect(throws: CancellationError.self) { try await cancellingValue(of: canceller.start { try await provider.createFolder(at: CloudPath("/new")) }) }

			withExtendedLifetime(provider) {
				#expect(server.paths.isEmpty)
				#expect(server.openConnectionCount == 1)
			}
		}

		@Test(arguments: [false, true])
		func folderCreationCancelledDuringItsRequestIsFinished(isReparsePoint: Bool) async throws {
			var configuration = SMBServerConfiguration()
			configuration.marksNewItemsAsReparsePoints = isReparsePoint
			let server = SMBServerFake(configuration)
			let provider = try server.makeProvider()
			let canceller = TaskCanceller<Void>()
			server.reactOnce(to: { $0 == .createFolder("new") }, with: { _ in
				canceller.cancel()
				return .proceed
			})

			try await cancellingValue(of: canceller.start { try await provider.createFolder(at: CloudPath("/new")) })

			withExtendedLifetime(provider) {
				#expect(server.paths == ["new\\"])
				#expect(server.openPaths.isEmpty)
				#expect(server.openConnectionCount == 1)
			}
		}

		@Test(arguments: SMBServerProfile.allCases)
		func itemBelowFileOrMissingFolderIsNotFound(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { _ = $0.addFile("file.txt") }
			let provider = try server.makeProvider()

			for path in ["/none", "/none/child", "/file.txt/child"].map(CloudPath.init) {
				#expect(try await !provider.checkForItemExistence(at: path), "\(path.path)")
				await #expect(throws: CloudProviderError.itemNotFound, "\(path.path)") { try await provider.fetchItemList(forFolderAt: path, withPageToken: nil) }
				await #expect(throws: CloudProviderError.itemNotFound, "\(path.path)") { try await provider.deleteFolder(at: path) }
			}
		}

		/// Another client has marked the item for deletion but can still change its mind.
		@Test
		func itemMarkedByOtherClientIsNotReportedAsMissing() async {
			let server = SMBServerFake()
			server.withTree { tree in
				let node = tree.addFile("a")
				tree.openForOtherClient("a")
				node.isMarkedForDeletion = true
			}

			await #expect(throws: SMBError.status(SMBStatus.deletePending.rawValue)) { try await server.makeProvider().fetchItemMetadata(at: CloudPath("/a")) }
		}

		/// A NAS whose drive isn't mounted has no such share for a while, which mustn't look like a deleted vault.
		@Test
		func missingShareIsNotReportedAsMissingItem() async throws {
			let provider = try SMBCloudProvider(connection: SMBServerFake().makeConnection(share: "nothing"))

			await #expect(throws: SMBError.status(SMBStatus.badNetworkName.rawValue)) { try await provider.fetchItemMetadata(at: CloudPath("/a")) }
		}

		@Test
		func deniedLocalNetworkIsNoInternetConnection() async {
			let server = SMBServerFake()
			server.connectError = LocalNetworkAccessDeniedError()

			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().fetchItemMetadata(at: CloudPath("/a")) }
		}

		// MARK: - Metadata and Listings

		@Test(arguments: SMBServerProfile.allCases)
		func listingAndMetadataAgree(profile: SMBServerProfile) async throws {
			let server = SMBServerFake(profile)
			server.withTree { tree in
				tree.addFile("d\\file", "12345")
				tree.addFolder("d\\folder")
				tree.addLink("d\\link to file", to: "d\\file")
				tree.addLink("d\\link to folder", to: "d\\folder")
			}
			let provider = try server.makeProvider()

			let items = try await provider.fetchItemList(forFolderAt: CloudPath("/d"), withPageToken: nil).items

			for item in items {
				#expect(try await provider.fetchItemMetadata(at: item.cloudPath) == item)
			}
			#expect(items.map(\.itemType) == (profile == .samba ? [.file, .folder, .file, .folder] : [.file, .folder, .symlink, .symlink]))
			#expect(items.map(\.size) == (profile == .samba ? [5, nil, 5, nil] : [5, nil, nil, nil]))
			#expect(items.map { $0.version != nil } == (profile == .samba ? [true, false, true, false] : [true, false, false, false]))
			#expect(server.openPaths.isEmpty)
		}

		/// A server reports 0 for a time that it doesn't know. A version without it could miss a change.
		@Test(arguments: [true, false])
		func fileWithUnknownTimeHasNoVersion(isChangeTime: Bool) async throws {
			let server = SMBServerFake(.samba)
			server.withTree { tree in
				tree.addFile("file")
				if isChangeTime {
					tree.node(at: "file")?.changeTime = 0
				} else {
					tree.node(at: "file")?.lastWriteTime = 0
				}
			}
			let provider = try server.makeProvider()

			#expect(try await provider.fetchItemMetadata(at: CloudPath("/file")).version == nil)
			#expect(try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil).items.map(\.version) == [nil])
		}

		@Test
		func linkedFolderIsListedIfServerFollowsLinks() async throws {
			for profile in SMBServerProfile.allCases {
				let server = SMBServerFake(profile)
				server.withTree { tree in
					tree.addFile("folder\\child")
					tree.addLink("link", to: "folder")
				}
				let provider = try server.makeProvider()

				if profile == .samba {
					#expect(try await provider.fetchItemList(forFolderAt: CloudPath("/link"), withPageToken: nil).items.map(\.name) == ["child"])
				} else {
					await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.fetchItemList(forFolderAt: CloudPath("/link"), withPageToken: nil) }
				}
			}
		}

		/// A folder with the name of a temporary upload and a file with a similar name aren't left over from an upload.
		@Test
		func listingLeavesOutTemporaryUploadsAndUnusableNames() async throws {
			let temporaryName = TemporaryUploadName.make()
			let folderName = TemporaryUploadName.make()
			let similarName = temporaryName + "x"
			let server = SMBServerFake()
			server.withTree { tree in
				tree.addFile(temporaryName)
				tree.addFolder(folderName)
				tree.addFile(similarName)
				for name in ["a", "b/c", "d:e", "f\0"] {
					tree.addFile(name)
				}
				tree.addFile("placeholder").name = "g\\h"
				tree.addFile(String(repeating: "i", count: 256))
				tree.addFile(String(repeating: "j", count: 255))
			}

			let listed = try await listAllPages(of: server.makeProvider(maxPageSize: 1))

			#expect(listed == [[folderName], [similarName], ["a"], [String(repeating: "j", count: 255)]])
		}

		@Test
		func largeFolderIsListedOnceAcrossPages() async throws {
			let names = (0 ..< 1500).map { "item with a somewhat longer name \($0)" }
			let server = SMBServerFake()
			server.withTree { tree in names.forEach { tree.addFile($0, "") } }

			let listed = try await listAllPages(of: server.makeProvider(maxPageSize: 500))

			#expect(listed.map(\.count) == [500, 500, 500])
			#expect(listed.flatMap(\.self).sorted() == names.sorted())
			#expect(server.operations.count { $0 == .list("") } > 2)
		}

		/// The server starts over instead of ending the listing, once with entries and once without any.
		@Test(arguments: [true, false])
		func endlessListingThrows(hasEntries: Bool) async throws {
			let server = SMBServerFake()
			server.repeatsListings = true
			server.withTree { tree in
				if hasEntries {
					tree.addFile("a")
				}
			}
			let connection = server.makeConnection()
			let folder = try await connection.open("", .readTarget)

			await #expect(throws: SMBError.unexpectedResponse) { try await folder.forEachEntry(maxCount: 100) { _ in } }
			if !hasEntries {
				await #expect(throws: SMBError.unexpectedResponse) { try await server.makeProvider().fetchItemList(forFolderAt: .root, withPageToken: nil) }
			}
		}

		@Test
		func listingStartsOverOnceAfterDrop() async throws {
			let server = SMBServerFake()
			server.withTree { tree in (0 ..< 1500).forEach { tree.addFile("item with a somewhat longer name \($0)", "") } }
			let provider = try server.makeProvider()
			server.reactOnce(to: { $0 == .list("") }, with: { server in
				// The first page is delivered and the second one is lost.
				server.reactOnce(to: { $0 == .list("") }, with: { _ in .cut(applied: true) })
				return .proceed
			})

			#expect(try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil).items.count == 1500)
			#expect(server.connectionCount == 2)

			server.react = { request, _ in request.operation == .list("") ? .cut(applied: false) : .proceed }
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil) }
			#expect(server.connectionCount == 3)
		}

		// MARK: - Helpers

		private func listAllPages(of provider: SMBCloudProvider) async throws -> [[String]] {
			var pages = [[String]]()
			var pageToken: String?
			repeat {
				let page = try await provider.fetchItemList(forFolderAt: .root, withPageToken: pageToken)
				pages.append(page.items.map(\.name))
				pageToken = page.nextPageToken
			} while pageToken != nil
			return pages
		}
	}
}

extension SMBServerFake {
	func makeProvider(maxPageSize: Int = .max, clock: ManualClock = ManualClock(), sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }) throws -> SMBCloudProvider {
		return try SMBCloudProvider(connection: makeConnection(clock: clock), maxPageSize: maxPageSize, sleep: sleep)
	}
}
