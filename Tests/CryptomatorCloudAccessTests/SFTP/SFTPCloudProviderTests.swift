//
//  SFTPCloudProviderTests.swift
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
@testable import CryptomatorCloudAccessSFTP

extension UnitTests {
	final class SFTPCloudProviderTests {
		private let temporaryDirectoryURL: URL
		private let localURL: URL

		init() throws {
			self.temporaryDirectoryURL = try makeTemporaryDirectory()
			self.localURL = try makeLocalFile(in: temporaryDirectoryURL, content: "new content")
		}

		deinit {
			removeItemRecordingFailure(at: temporaryDirectoryURL)
		}

		private var downloadURL: URL {
			return temporaryDirectoryURL.appending(component: UUID().uuidString, directoryHint: .notDirectory)
		}

		private func names(_ provider: SFTPCloudProvider, _ path: String = "/") async throws -> [String] {
			return try await provider.fetchItemListExhaustively(forFolderAt: CloudPath(path)).items.map(\.name)
		}

		// MARK: - Contract

		@Test
		func mutationGuards() async throws {
			for testCase in MutationGuardCases.make(localURL: localURL, trace: { _ in [] }) {
				let server = SFTPServerFake {
					$0.files.addFile("/home/file.txt")
					$0.files.addFolder("/home/folder")
				}
				let provider = try server.makeProvider()
				await #expect(throws: testCase.expected, "\(testCase.name)") { try await testCase.operation(provider) }
				#expect(server.files.paths() == ["/home/file.txt", "/home/folder"], "\(testCase.name)")
			}
		}

		/// A NUL character would end the connection.
		@Test
		func unusablePathsAreRefusedWithoutARequest() async throws {
			let paths = try MutationGuardCases.unresolvablePaths() + [CloudPath("/a\u{0}b"), CloudPath("/..\u{0}")]
			let cases = MutationGuardCases.makeRootCases(localURL: localURL) + MutationGuardCases.makeInvalidPathCases(localURL: localURL, downloadURL: downloadURL, paths: paths)
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			for testCase in cases {
				await #expect(throws: testCase.expected, "\(testCase.name)") { try await testCase.operation(provider) }
			}
			await #expect(throws: CloudProviderError.invalidPath) { try await provider.moveFolder(from: CloudPath("/a"), to: CloudPath("/a/b")) }
			#expect(server.log.isEmpty)
		}

		@Test
		func cancelledTaskSendsNoRequest() async throws {
			let server = SFTPServerFake()
			try await assertThrowsCancellationErrorInCancelledTask(server.makeProvider())
			#expect(server.log.isEmpty)
		}

		@Test
		func basePathIsTheRoot() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/srv")
				$0.files.addFile("/srv/file")
				$0.files.addLink("/linked", to: "/srv")
			}
			for basePath in ["/srv", "/linked"] {
				let provider = try server.makeProvider(credential: SFTPServerFake.credential(basePath: CloudPath(basePath)))
				#expect(try await names(provider) == ["file"])
			}
			let rootProvider = try server.makeProvider(credential: SFTPServerFake.credential(basePath: .root))
			#expect(try await rootProvider.fetchItemMetadata(at: CloudPath("/srv/file")).itemType == .file)
		}

		// MARK: - Listing

		@Test
		func listing() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/a", "12345", time: 1234)
				$0.files.addFolder("/home/folder")
				$0.files.addLink("/home/file-link", to: "a")
				$0.files.addLink("/home/folder-link", to: "folder")
				$0.files.addLink("/home/dead-link", to: "missing")
				$0.files.addFile("/home/.hidden")
				$0.files.addFile("/home/.cryptomator-upload-\(UUID().uuidString)")
				$0.files.addFile("/home/.cryptomator-upload-notes")
				$0.files.addFolder("/home/.cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F")
				$0.files.addNode(Array("/home/".utf8) + [0xFF, 0xFE], .file(Data()))
				// An empty name, which isn't the end of the folder.
				$0.files.addNode(Array("/home/".utf8), .file(Data()))
				$0.files.addNode(Array("/home/nul\u{0}name".utf8), .file(Data()))
			}
			for maxPageSize in [Int.max, 3] {
				let items = try await server.makeProvider(maxPageSize: maxPageSize).fetchItemListExhaustively(forFolderAt: .root).items
				let types = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.itemType) })
				#expect(types == ["a": .file, "folder": .folder, "file-link": .file, "folder-link": .folder, "dead-link": .symlink, ".hidden": .file, ".cryptomator-upload-notes": .file, ".cryptomator-upload-E621E1F8-C36C-495A-93FC-0C247A3E6E5F": .folder])
				#expect(Set(items.filter(\.isAlias).map(\.name)) == ["file-link", "folder-link", "dead-link"])
				let file = try #require(items.first { $0.name == "a" })
				#expect(file.size == 5)
				#expect(file.lastModifiedDate == Date(timeIntervalSince1970: 1234))
			}
		}

		@Test
		func listingOfNoFolder() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file") }
			let provider = try server.makeProvider()
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.fetchItemList(forFolderAt: CloudPath("/file"), withPageToken: nil) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath("/missing"), withPageToken: nil) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.fetchItemList(forFolderAt: CloudPath("/file/below"), withPageToken: nil) }
			// If the lookup that tells them apart is refused, too, the first refusal counts.
			server.fail("openFolder", .refuse(4))
			server.fail("lstat", .refuse(3))
			await #expect(throws: SFTPError.status(4)) { try await provider.fetchItemList(forFolderAt: CloudPath("/file"), withPageToken: nil) }
		}

		/// The names arrive in several answers, and the lookups of the links use the same channel in between.
		@Test
		func listingOfManyLinks() async throws {
			let server = SFTPServerFake { state in
				state.files.addFile("/home/file")
				for index in 0 ..< 250 {
					state.files.addLink("/home/link\(index)", to: "file")
				}
			}
			let provider = try server.makeProvider()
			let items = try await provider.fetchItemListExhaustively(forFolderAt: .root).items
			#expect(items.count == 251)
			// Four names per answer, "." and ".." included, and one request for the end.
			#expect(server.log(startingWith: "readFolder").count == 65)
			#expect(items.allSatisfy { $0.itemType == .file })
		}

		@Test
		func hugeSizeIsNoTrap() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.nodes[Array("/home/file".utf8)]?.reportedSize = .max
			}
			let provider = try server.makeProvider()
			#expect(try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil).items.map(\.size) == [.max])
			await #expect(throws: SFTPError.fileChangedDuringDownload) { try await provider.downloadFile(from: CloudPath("/file"), to: self.downloadURL, progress: Progress(), onTaskCreation: nil) }
		}

		/// The items exist, so `itemNotFound` would be wrong.
		@Test
		func deniedReads() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
			}
			let provider = try server.makeProvider()
			server.fail("openFolder", .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await provider.fetchItemList(forFolderAt: CloudPath("/folder"), withPageToken: nil) }
			server.fail("open /home/file", .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await provider.downloadFile(from: CloudPath("/file"), to: self.downloadURL) }
			server.fail("lstat /home/file", .refuse(3))
			await #expect(throws: SFTPError.status(3)) { try await provider.fetchItemMetadata(at: CloudPath("/file")) }
		}

		/// `itemNotFound` would make a vault on a drive that was removed look deleted.
		@Test
		func basePathThatDisappearsIsNoMissingItem() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/a")
				$0.files.addFolder("/home/folder/b")
			}
			let provider = try server.makeProvider()
			server.fail("lstat /home/folder/a", .otherClient { $0.remove("/home") })
			await #expect(throws: SFTPError.basePathNotFound) { try await provider.deleteFolder(at: CloudPath("/folder")) }
			await #expect(throws: SFTPError.basePathNotFound) { try await provider.fetchItemMetadata(at: CloudPath("/folder")) }
			await #expect(throws: SFTPError.basePathNotFound) { try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil) }
			await #expect(throws: SFTPError.basePathNotFound) { try await provider.deleteFile(at: CloudPath("/file")) }
			#expect(server.connectionCount == 1)
		}

		// MARK: - Restarts

		@Test
		func readsStartOverOnceAfterALoss() async throws {
			let content = String(repeating: "x", count: 100_000)
			let configure: (inout SFTPServerFake.State) -> Void = { state in
				state.files.addFile("/home/file", content)
				for index in 0 ..< 10 {
					state.files.addFile("/home/item\(index)")
				}
			}
			// The third request for names follows after 6 items were saved.
			for (request, occurrence) in [("lstat /home/file", 1), ("readFolder", 3), ("read ", 3)] {
				let server = SFTPServerFake(configure)
				let provider = try server.makeProvider(maxPageSize: 4)
				server.fail(request, occurrence: occurrence, .cutAfter)
				let localURL = downloadURL
				switch request {
				case "readFolder":
					#expect(try await names(provider).sorted() == ["file"] + (0 ..< 10).map { "item\($0)" })
				case "read ":
					_ = try await provider.downloadFile(from: CloudPath("/file"), to: localURL)
					#expect(try Data(contentsOf: localURL) == Data(content.utf8))
				default:
					#expect(try await provider.fetchItemMetadata(at: CloudPath("/file")).size == content.count)
				}
				#expect(server.connectionCount == 2, "\(request)")
			}
		}

		@Test
		func readsFailAfterASecondLoss() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", String(repeating: "x", count: 100_000)) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			server.fail("read ", occurrence: 2, .cutAfter)
			server.fail("read ", occurrence: 3, .cutAfter)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
			#expect(server.connectionCount == 2)
		}

		// MARK: - Download

		@Test
		func downloadStartsOverOnceIfTheFileChanges() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", String(repeating: "a", count: 70000)) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			let progress = Progress()
			server.fail("read ", occurrence: 2, .otherClient { files in
				files.time += 1
				files.nodes[Array("/home/file".utf8)]?.content = .file(Data(repeating: 98, count: 70000))
				files.nodes[Array("/home/file".utf8)]?.modificationTime += 1
			})
			let fractions = OSAllocatedUnfairLock(initialState: [Double]())
			// After the last read of each attempt, and at the first of the second.
			for (request, occurrence) in [("attributes", 2), ("read ", 5), ("attributes", 4)] {
				server.fail(request, occurrence: occurrence, .otherClient { _ in fractions.withLock { $0.append(progress.fractionCompleted) } })
			}
			// A second completion of the bytes finishes the progress although its fraction stays below 1.
			server.fail("attributes", occurrence: 4, .otherClient { _ in #expect(!progress.isFinished) })
			_ = try await provider.downloadFile(from: CloudPath("/file"), to: localURL, progress: progress, onTaskCreation: nil)
			#expect(try Data(contentsOf: localURL) == Data(repeating: 98, count: 70000))
			let values = fractions.withLock { $0 }
			#expect(values.count == 3)
			#expect(values.first.map { $0 > 0.99 && $0 < 1 } == true, "\(values)")
			#expect(values.dropFirst().first == 0, "\(values)")
			#expect(values.last.map { $0 > 0.99 && $0 < 1 } == true, "\(values)")
			#expect(progress.isFinished)
		}

		@Test
		func downloadOfAFileWithoutASizeShowsNoProgress() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file", String(repeating: "a", count: 70000))
				$0.reportsSize = false
			}
			let progress = Progress()
			server.fail("attributes", occurrence: 2, .otherClient { _ in #expect(progress.fractionCompleted == 0) })
			_ = try await server.makeProvider().downloadFile(from: CloudPath("/file"), to: downloadURL, progress: progress, onTaskCreation: nil)
			#expect(server.log(startingWith: "attributes").count == 2)
			#expect(progress.isFinished)
		}

		@Test
		func cancelledDownloadStopsReading() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", String(repeating: "a", count: 100_000)) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			server.fail("read ", .hold)
			let task = Task { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
			await server.waitForRequests("read ", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.log(startingWith: "read ").count == 1)
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		@Test
		func downloadStartsOverIfItEndsEarly() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", String(repeating: "a", count: 70000)) }
			let localURL = downloadURL
			server.fail("read ", occurrence: 2, .endOfFile)
			_ = try await server.makeProvider().downloadFile(from: CloudPath("/file"), to: localURL)
			#expect(try Data(contentsOf: localURL).count == 70000)
			#expect(server.log(startingWith: "open ").count == 2)
		}

		/// The server reports the size only at the end, and by then part of the file is missing.
		@Test
		func downloadIsComparedWithASizeThatComesLate() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file", String(repeating: "a", count: 70000))
				$0.reportsSize = false
			}
			let localURL = downloadURL
			server.fail("read ", occurrence: 2, .endOfFile)
			server.fail("attributes", occurrence: 2, .reconfigure { $0.reportsSize = true })
			_ = try await server.makeProvider().downloadFile(from: CloudPath("/file"), to: localURL)
			#expect(try Data(contentsOf: localURL).count == 70000)
		}

		@Test
		func downloadFailsIfTheFileKeepsChanging() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", "content") }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			for occurrence in [1, 3] {
				server.fail("read ", occurrence: occurrence, .otherClient { $0.nodes[Array("/home/file".utf8)]?.content = .file(Data(count: occurrence)) })
			}
			await #expect(throws: SFTPError.fileChangedDuringDownload) { try await provider.downloadFile(from: CloudPath("/file"), to: localURL) }
			#expect(!FileManager.default.fileExists(atPath: localURL.path))
		}

		/// A replacement by a rename leaves the open file as it was. The date must not be the one of the newer content, or the app would take the old one for current.
		@Test(arguments: [3, 100_000])
		func downloadGoesOnIfTheFileIsReplaced(size: Int) async throws {
			let content = String(repeating: "a", count: size)
			let server = SFTPServerFake { $0.files.addFile("/home/file", content) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			server.fail("read ", .otherClient { $0.addFile("/home/file", "newer", time: 2000) })
			let metadata = try await provider.downloadFile(from: CloudPath("/file"), to: localURL)
			#expect(try Data(contentsOf: localURL) == Data(content.utf8))
			#expect(metadata.lastModifiedDate == Date(timeIntervalSince1970: 1000))
			#expect(server.log(startingWith: "open ").count == 1)
		}

		/// A small file is judged by its lookup, so it is read again. A large one is judged by the open file.
		@Test(arguments: [(3, 2), (100_000, 1)])
		func downloadOfAFileThatIsReplacedBeforeItIsOpened(size: Int, openCount: Int) async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", String(repeating: "a", count: size)) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			server.fail("open ", .otherClient { $0.addFile("/home/file", "newer", time: 2000) })
			let metadata = try await provider.downloadFile(from: CloudPath("/file"), to: localURL)
			#expect(try Data(contentsOf: localURL) == Data("newer".utf8))
			#expect(metadata.lastModifiedDate == Date(timeIntervalSince1970: 2000))
			#expect(metadata.size == 5)
			#expect(server.log(startingWith: "open ").count == openCount)
		}

		/// Without a date at the end, nobody knows that the file was replaced by an older one of the same size.
		@Test
		func downloadHasNoDateIfTheServerDoesNotConfirmIt() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file", "newer", time: 2000) }
			let provider = try server.makeProvider()
			let localURL = downloadURL
			server.fail("open ", .otherClient { $0.addFile("/home/file", "older", time: 1000) })
			server.fail("attributes", .reconfigure { $0.reportsDate = false })
			let metadata = try await provider.downloadFile(from: CloudPath("/file"), to: localURL)
			#expect(try Data(contentsOf: localURL) == Data("older".utf8))
			#expect(metadata.lastModifiedDate == nil)
			#expect(metadata.version == nil)
		}

		/// A small file is judged by its lookup and a large one by the open file.
		@Test(arguments: [3, 100_000])
		func versionOfAnUnchangedFile(size: Int) async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file", String(repeating: "a", count: size))
				$0.files.addLink("/home/link", to: "file")
				$0.files.addFolder("/home/folder")
				$0.files.addLink("/home/dead-link", to: "missing")
			}
			let provider = try server.makeProvider()
			let version = try #require(try await provider.fetchItemMetadata(at: CloudPath("/file")).version)
			let items = try await provider.fetchItemListExhaustively(forFolderAt: .root).items
			#expect(items.reduce(into: [:]) { $0[$1.name] = $1.version } == ["file": version, "link": version])
			#expect(try await provider.downloadFile(from: CloudPath("/file"), to: downloadURL).version == version)
			for path in ["/folder", "/dead-link"] {
				#expect(try await provider.fetchItemMetadata(at: CloudPath(path)).version == nil, "\(path)")
			}
			server.withState { $0.reportsDate = false }
			#expect(try await provider.fetchItemMetadata(at: CloudPath("/file")).version == nil)
			server.withState {
				$0.reportsDate = true
				$0.reportsSize = false
			}
			#expect(try await provider.fetchItemMetadata(at: CloudPath("/file")).version == nil)
		}

		@Test
		func downloadMarksAliases() async throws {
			let provider = try SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/file")
				$0.files.addLink("/home/folder-link", to: "folder")
				$0.files.addLink("/home/folder/link", to: "file")
			}.makeProvider()
			for (path, isAlias) in [("/folder/file", false), ("/folder/link", true), ("/folder-link/file", true)] {
				#expect(try await provider.downloadFile(from: CloudPath(path), to: downloadURL).isAlias == isAlias, "\(path)")
			}
		}

		@Test
		func downloadOfNoFile() async throws {
			let provider = try SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addLink("/home/dead-link", to: "missing")
			}.makeProvider()
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: CloudPath("/folder"), to: self.downloadURL) }
			await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.downloadFile(from: CloudPath("/dead-link"), to: self.downloadURL) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/missing"), to: self.downloadURL) }
			await #expect(throws: CloudProviderError.itemNotFound) { try await provider.downloadFile(from: CloudPath("/missing/file"), to: self.downloadURL) }
		}

		// MARK: - Create

		@Test
		func createFolderErrors() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addLink("/home/dead-link", to: "missing")
				$0.files.protectedPaths = [Array("/home/protected".utf8)]
			}
			let provider = try server.makeProvider()
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/file")) }
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.createFolder(at: CloudPath("/dead-link")) }
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await provider.createFolder(at: CloudPath("/missing/folder")) }
			await #expect(throws: SFTPError.status(3)) { try await provider.createFolder(at: CloudPath("/protected")) }
			server.withState { $0.files.isFull = true }
			await #expect(throws: CloudProviderError.quotaInsufficient) { try await provider.createFolder(at: CloudPath("/folder")) }
			server.fail("freeSpace", .refuse(8))
			await #expect(throws: SFTPError.status(4)) { try await provider.createFolder(at: CloudPath("/folder")) }
		}

		/// Nobody knows whether the server ran the request, so it isn't sent again.
		@Test(arguments: [SFTPFault.cutBefore, .cutAfter])
		func changesAreNotRepeated(fault: SFTPFault) async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/file") }
			let provider = try server.makeProvider()
			server.fail("createFolder", fault)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.createFolder(at: CloudPath("/folder")) }
			server.fail("removeFile", fault)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.deleteFile(at: CloudPath("/file")) }
			#expect(server.log(startingWith: "createFolder").count == 1)
			#expect(server.log(startingWith: "removeFile").count == 1)
		}

		// MARK: - Delete

		/// The server answers the removal of a folder like that of a missing item if a file is there, which a vault takes as proof that the item is gone.
		@Test
		func deleteOfTheWrongType() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
				$0.files.addLink("/home/file-link", to: "file")
				$0.files.addLink("/home/folder-link", to: "folder")
			}
			let provider = try server.makeProvider()
			for path in ["/file", "/file-link"] {
				await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFolder(at: CloudPath(path)) }
			}
			for path in ["/folder", "/folder-link"] {
				await #expect(throws: CloudProviderError.itemTypeMismatch) { try await provider.deleteFile(at: CloudPath(path)) }
			}
			#expect(server.log(startingWith: "remove").isEmpty)
		}

		@Test
		func deleteOfAFileThatDisappears() async {
			let server = SFTPServerFake { $0.files.addFile("/home/file") }
			server.fail("removeFile", .otherClient { $0.remove("/home/file") })
			await #expect(throws: CloudProviderError.itemNotFound) { try await server.makeProvider().deleteFile(at: CloudPath("/file")) }
		}

		/// The folder is gone, so the delete must not end like one that was stopped.
		@Test
		func cancellationAfterTheLastDeleteDoesNotCount() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/file")
			}
			let provider = try server.makeProvider()
			server.fail("removeFile", .otherClient { $0.remove("/home/folder/file") })
			server.fail("removeFolder", .hold)
			let task = Task { try await provider.deleteFolder(at: CloudPath("/folder")) }
			await server.waitForRequests("removeFolder", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			try await cancellingValue(of: task)
			#expect(server.files.paths().isEmpty)
		}

		/// The items may still exist, so neither `itemNotFound` nor a success is right.
		@Test
		func refusedDeletes() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/inside")
			}
			let provider = try server.makeProvider()
			for (request, status) in [("removeFile", UInt32(3)), ("removeFile", 4), ("lstat /home/file", 3)] {
				server.fail(request, .refuse(status))
				await #expect(throws: CloudProviderError.deletionIncomplete, "\(request)") { try await provider.deleteFile(at: CloudPath("/file")) }
			}
			for request in ["lstat /home/folder", "openFolder /home/folder", "readFolder", "removeFolder"] {
				server.fail(request, .refuse(3))
				await #expect(throws: CloudProviderError.deletionIncomplete, "\(request)") { try await provider.deleteFolder(at: CloudPath("/folder")) }
				#expect(server.files.content("/home/folder/inside") != nil || request == "removeFolder", "\(request)")
			}
			#expect(server.files.paths() == ["/home/file", "/home/folder"])
		}

		/// Opening a folder follows a link, so no other operation may take the only channel after the lookup.
		@Test(arguments: ["/home/folder", "/home/folder/sub"])
		func deleteFolderOpensItRightAfterItsLookup(path: String) async throws {
			let server = SFTPServerFake {
				$0.maxChannelCount = 1
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/sub")
				$0.files.addFile("/home/file")
			}
			let provider = try server.makeProvider()
			server.fail("lstat \(path)", .hold)
			let task = Task { try await provider.deleteFolder(at: CloudPath("/folder")) }
			await server.waitForRequests("lstat \(path)", count: 1)
			let lookup = Task { try await provider.fetchItemMetadata(at: CloudPath("/file")) }
			// The waiting task makes the connection ask for a second channel.
			await server.waitForRequests("openChannel", count: 2)
			server.releaseHeldAnswers()
			try await cancellingValue(of: task)
			_ = try await cancellingValue(of: lookup)
			let log = server.operationLog(ofConnection: 1)
			let index = try #require(log.firstIndex(of: "lstat \(path)"))
			#expect(log[index + 1] == "openFolder \(path)")
			#expect(server.log(startingWith: "lstat /home/folder").count == 2)
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The listing of the parent folder still reported a folder.
		@Test
		func deleteFolderDoesNotEnterALinkThatReplacesASubfolder() async {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/kept")
				$0.files.addFile("/home/kept/file")
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/a")
				$0.files.addFolder("/home/folder/b")
			}
			server.fail("removeFolder /home/folder/a", .otherClient {
				$0.remove("/home/folder/b")
				$0.addLink("/home/folder/b", to: "../kept")
			})
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.paths() == ["/home/folder", "/home/folder/b", "/home/kept", "/home/kept/file"])
		}

		@Test
		func cancelledDeleteOfAFolderStopsBetweenItems() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/a")
				$0.files.addFolder("/home/folder/b")
			}
			let provider = try server.makeProvider()
			server.fail("removeFolder /home/folder/a", .hold)
			let task = Task { try await provider.deleteFolder(at: CloudPath("/folder")) }
			await server.waitForRequests("removeFolder", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.paths() == ["/home/folder", "/home/folder/b"])
		}

		@Test
		func deletingLinksKeepsTheirTargets() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/inside")
				$0.files.addLink("/home/file-link", to: "file")
				$0.files.addLink("/home/folder-link", to: "folder")
				$0.files.addLink("/home/dead-link", to: "missing")
				$0.files.addFolder("/home/deleted")
				$0.files.addLink("/home/deleted/link", to: "../folder")
			}
			let provider = try server.makeProvider()
			try await provider.deleteFile(at: CloudPath("/file-link"))
			try await provider.deleteFolder(at: CloudPath("/folder-link"))
			try await provider.deleteFile(at: CloudPath("/dead-link"))
			try await provider.deleteFolder(at: CloudPath("/deleted"))
			#expect(server.files.paths() == ["/home/file", "/home/folder", "/home/folder/inside"])
		}

		@Test
		func deleteFolderDeletesEverythingBelow() async throws {
			let server = SFTPServerFake { state in
				state.files.addFolder("/home/folder")
				state.files.addFolder("/home/folder/a\u{301}")
				state.files.addFolder("/home/folder/\u{301}combining")
				state.files.addFile("/home/folder/.cryptomator-upload-\(UUID().uuidString)")
				for index in 0 ..< 120 {
					state.files.addFile("/home/folder/\(index)")
					state.files.addFile("/home/folder/a\u{301}/\(index)")
				}
			}
			try await server.makeProvider().deleteFolder(at: CloudPath("/folder"))
			#expect(server.files.paths().isEmpty)
		}

		@Test
		func deleteFolderGoesOnAfterARefusal() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/sub")
				$0.files.addFile("/home/folder/sub/protected")
				$0.files.addFile("/home/folder/sub/z")
				$0.files.addFile("/home/folder/z")
				$0.files.protectedPaths = [Array("/home/folder/sub/protected".utf8)]
			}
			let provider = try server.makeProvider()
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.paths() == ["/home/folder", "/home/folder/sub", "/home/folder/sub/protected"])
		}

		/// A name with a NUL would be cut off and name another item.
		@Test
		func deleteFolderRefusesNamesThatNoPathCanHold() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addNode(Array("/home/folder/name\u{0}rest".utf8), .file(Data()))
				$0.files.addNode(Array("/home/folder/".utf8) + [0xFF], .file(Data()))
			}
			// Another client creates the item with the shorter name after the listing.
			server.fail("removeFolder", .otherClient { $0.addFile("/home/folder/name") })
			let provider = try server.makeProvider()
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await provider.deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.content("/home/folder/name") == "content")
			#expect(server.log(startingWith: "removeFile").isEmpty)
		}

		@Test
		func deleteFolderStopsAfterALoss() async {
			let configure: (inout SFTPServerFake.State) -> Void = { state in
				state.files.addFolder("/home/folder")
				state.files.addFolder("/home/folder/a")
				state.files.addFile("/home/folder/a/protected")
				state.files.addFolder("/home/folder/b")
				state.files.addFile("/home/folder/b/file")
			}
			let server = SFTPServerFake(configure)
			server.fail("removeFile /home/folder/a", .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.content("/home/folder/b/file") != nil)

			let refusingServer = SFTPServerFake {
				configure(&$0)
				$0.files.protectedPaths = [Array("/home/folder/a/protected".utf8)]
			}
			refusingServer.fail("removeFile /home/folder/b", .cutBefore)
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await refusingServer.makeProvider().deleteFolder(at: CloudPath("/folder")) }
		}

		@Test
		func deleteFolderToleratesItemsThatAreGone() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/sub")
				$0.files.addFile("/home/folder/file")
			}
			server.fail("removeFile", .otherClient { $0.remove("/home/folder/file") })
			server.fail("openFolder /home/folder/sub", .otherClient { $0.remove("/home/folder/sub") })
			try await server.makeProvider().deleteFolder(at: CloudPath("/folder"))
			#expect(server.files.paths().isEmpty)
		}

		/// The server answers the removal of a file like that of a missing item.
		@Test
		func deleteFolderNoticesAFileInItsPlace() async {
			let server = SFTPServerFake { $0.files.addFolder("/home/folder") }
			server.fail("removeFolder", .otherClient {
				$0.remove("/home/folder")
				$0.addFile("/home/folder")
			})
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder")) }
		}

		/// The lookup that would tell a missing folder from another item is refused, too, so the folder may still exist. The delete goes on.
		@Test(arguments: ["openFolder /home/folder/a", "removeFolder /home/folder/a"])
		func deleteFolderGoesOnAfterARefusedLookup(request: String) async {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFolder("/home/folder/a")
				$0.files.addFolder("/home/folder/b")
			}
			server.fail(request, .refuse(2))
			server.fail("lstat /home/folder/a", occurrence: 2, .refuse(3))
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.paths() == ["/home/folder", "/home/folder/a"])
		}

		/// No refusal of a parent folder follows here, so only the refused lookup shows that the folder may still exist.
		@Test(arguments: ["openFolder", "removeFolder"])
		func deleteFolderFailsAfterARefusedLookupOfTheFolder(request: String) async {
			let server = SFTPServerFake { $0.files.addFolder("/home/folder") }
			server.fail(request, .refuse(2))
			server.fail("lstat /home/folder", occurrence: 2, .refuse(3))
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder")) }
			#expect(server.files.paths() == ["/home/folder"])
		}

		/// More items than one batch holds, and a subfolder with a file of the same name.
		@Test
		func namedFileIsDeletedAfterEverythingElse() async throws {
			let server = SFTPServerFake { state in
				state.files.addFolder("/home/folder")
				state.files.addFile("/home/folder/last")
				state.files.addFolder("/home/folder/sub")
				state.files.addFile("/home/folder/sub/last")
				for index in 0 ..< 150 {
					state.files.addFile("/home/folder/\(index)")
				}
			}
			try await server.makeProvider().deleteFolder(at: CloudPath("/folder"), deletingLast: "last")
			let removals = server.log(startingWith: "remove")
			#expect(removals.suffix(2) == ["removeFile /home/folder/last", "removeFolder /home/folder"])
			#expect(removals.count == 154)
			#expect(server.files.paths().isEmpty)
		}

		@Test
		func namedFileStaysIfAnotherItemIsRefused() async {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/last")
				$0.files.addFile("/home/folder/refused")
				$0.files.protectedPaths = [Array("/home/folder/refused".utf8)]
			}
			await #expect(throws: CloudProviderError.deletionIncomplete) { try await server.makeProvider().deleteFolder(at: CloudPath("/folder"), deletingLast: "last") }
			#expect(server.files.paths() == ["/home/folder", "/home/folder/last", "/home/folder/refused"])
		}

		// MARK: - Move

		@Test
		func moves() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/folder/inside")
				$0.files.addLink("/home/link", to: "folder")
			}
			let provider = try server.makeProvider()
			try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/folder/file"))
			try await provider.moveFolder(from: CloudPath("/link"), to: CloudPath("/moved-link"))
			try await provider.moveFile(from: CloudPath("/folder/file"), to: CloudPath("/moved-link/moved-file"))
			#expect(server.files.paths() == ["/home/folder", "/home/folder/inside", "/home/folder/moved-file", "/home/moved-link"])
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/moved-link")) }
		}

		/// A one-step rename would replace the empty folder.
		@Test
		func moveKeepsAnEmptyFolderThatAppearsAtItsTarget() async {
			let server = SFTPServerFake { $0.files.addFolder("/home/folder") }
			server.fail("rename", .otherClient { $0.addFolder("/home/target") })
			await #expect(throws: CloudProviderError.itemAlreadyExists) { try await server.makeProvider().moveFolder(from: CloudPath("/folder"), to: CloudPath("/target")) }
			#expect(server.files.paths() == ["/home/folder", "/home/target"])
		}

		/// The link and its target have different dates.
		@Test(arguments: ["/folder", "/link"])
		func moveWithALostReplyIsFoundOut(path: String) async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.time += 1
				$0.files.addLink("/home/link", to: "folder")
			}
			server.fail("rename", .cutAfter)
			try await server.makeProvider().moveFolder(from: CloudPath(path), to: CloudPath("/target"))
			#expect(server.log(startingWith: "rename").count == 1)
		}

		/// The server answers a missing source like a missing folder of the target.
		@Test
		func moveOfAnItemThatDisappears() async {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
			}
			server.fail("rename", .otherClient { $0.remove("/home/file") })
			await #expect(throws: CloudProviderError.itemNotFound) { try await server.makeProvider().moveFile(from: CloudPath("/file"), to: CloudPath("/folder/file")) }
		}

		/// `itemNotFound` would tell a vault that the source is gone.
		@Test
		func moveIntoAFolderThatDisappears() async {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file")
				$0.files.addFolder("/home/folder")
			}
			server.fail("rename", .otherClient { $0.remove("/home/folder") })
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await server.makeProvider().moveFile(from: CloudPath("/file"), to: CloudPath("/folder/file")) }
			#expect(server.files.paths() == ["/home/file"])
		}

		/// The lookup that would tell a missing source from a missing folder is refused, too, so the first refusal counts.
		@Test
		func refusedLookupAfterARefusedMove() async {
			let server = SFTPServerFake { $0.files.addFile("/home/file") }
			server.fail("rename", .refuse(2))
			server.fail("lstat /home/file", occurrence: 2, .refuse(3))
			await #expect(throws: CloudProviderError.parentFolderDoesNotExist) { try await server.makeProvider().moveFile(from: CloudPath("/file"), to: CloudPath("/target")) }
		}

		/// The server refused the move, so whatever is at the target later isn't the moved folder.
		@Test
		func refusedMoveIsNoLostReply() async {
			let server = SFTPServerFake { $0.files.addFolder("/home/folder") }
			server.fail("rename", .otherClient { $0.addFolder("/home/target") })
			server.fail("lstat /home/target", occurrence: 2, .otherClient { $0.remove("/home/folder") })
			server.fail("lstat /home/target", occurrence: 2, .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await server.makeProvider().moveFolder(from: CloudPath("/folder"), to: CloudPath("/target")) }
		}

		@Test
		func moveThatMayNotHaveHappenedFails() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/folder")
				$0.files.addFile("/home/file")
			}
			let provider = try server.makeProvider()
			server.fail("rename", .cutBefore)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/target")) }
			// Another client deletes the source and creates a folder at the target.
			server.fail("rename", .cutBefore)
			server.fail("lstat /home/folder", occurrence: 2, .otherClient {
				$0.time += 1
				$0.remove("/home/folder")
				$0.addFolder("/home/target")
			})
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.moveFolder(from: CloudPath("/folder"), to: CloudPath("/target")) }
			// Without dates, nothing proves the move.
			server.withState { $0.reportsDate = false }
			server.fail("rename", .cutAfter)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.moveFile(from: CloudPath("/file"), to: CloudPath("/moved")) }
		}

		// MARK: - Vault

		/// If the connection dropped after the name was deleted, the content would stay without one, and the file couldn't be listed.
		@Test
		func shortenedFileLosesItsNameLast() async throws {
			let server = SFTPServerFake {
				$0.files.addFolder("/home/d")
				$0.files.addFolder("/home/d/2")
				$0.files.addFolder("/home/d/2/30")
			}
			let shortening = try VaultFormat7ShorteningProviderDecorator(delegate: server.makeProvider(), vaultPath: .root)
			let cloudPath = CloudPath("/d/2/30/\(String(repeating: "n", count: 230)).c9r")
			_ = try await shortening.uploadFile(from: localURL, to: cloudPath, mode: .createOnly)
			let namePath = try #require(server.files.paths().first { $0.hasSuffix("/name.c9s") })
			server.withState { $0.files.addFile(namePath.replacing("name.c9s", with: "z")) }
			server.clearLog()
			try await shortening.deleteFile(at: cloudPath)
			// The other files are deleted at the same time, so their order isn't fixed.
			let deletedNames = server.log(startingWith: "removeFile").compactMap { $0.split(separator: "/").last }
			#expect(deletedNames.count == 3)
			#expect(Set(deletedNames.prefix(2)) == ["contents.c9r", "z"])
			#expect(deletedNames.last == "name.c9s")
			#expect(server.files.paths(below: "/home/d/2/30").isEmpty)
		}

		/// SFTP deletes a folder item by item, so a cancelled delete could leave the content without its name.
		@Test
		func cancelledDeleteOfAShortenedFileFinishes() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			let shortening = try VaultFormat7ShorteningProviderDecorator(delegate: provider, vaultPath: .root)
			try await provider.createFolder(at: CloudPath("/d"))
			try await provider.createFolder(at: CloudPath("/d/2"))
			try await provider.createFolder(at: CloudPath("/d/2/30"))
			let cloudPath = CloudPath("/d/2/30/\(String(repeating: "n", count: 230)).c9r")
			_ = try await shortening.uploadFile(from: localURL, to: cloudPath, mode: .createOnly)
			server.fail("removeFile", .hold)
			let task = Task { try await shortening.deleteFile(at: cloudPath) }
			await server.waitForRequests("removeFile", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			_ = try? await cancellingValue(of: task)
			#expect(server.files.paths(below: "/home/d/2/30").isEmpty)
		}
	}
}
