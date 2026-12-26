//
//  SSHConnectionTests.swift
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
	/// The connection's own code runs over a server in memory, mostly through the provider.
	final class SSHConnectionTests {
		private let temporaryDirectoryURL: URL
		private let largeFileURL: URL

		init() throws {
			self.temporaryDirectoryURL = try makeTemporaryDirectory()
			// Large enough for four writes, which the tests count.
			self.largeFileURL = try makeLocalFile(in: temporaryDirectoryURL, data: Data(repeating: 7, count: 100_000))
		}

		deinit {
			removeItemRecordingFailure(at: temporaryDirectoryURL)
		}

		private func upload(to path: String, through provider: SFTPCloudProvider) -> Task<CloudItemMetadata, Error> {
			return Task { [largeFileURL] in
				try await provider.uploadFile(from: largeFileURL, to: CloudPath(path), replaceExisting: false, progress: nil, onTaskCreation: nil)
			}
		}

		// MARK: - Answers

		/// One of the calls takes the bytes of both answers, and nothing arrives after that.
		@Test
		func answerIsFoundWhenAnotherCallTookItOffTheNetwork() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/a")
				$0.files.addFile("/home/b")
			}
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			for name in ["a", "b"] {
				server.fail("lstat /home/\(name)", .hold)
			}
			let tasks = ["/a", "/b"].map { path in Task { try await provider.fetchItemMetadata(at: CloudPath(path)) } }
			await server.waitForRequests("lstat /home/", count: 2)
			server.releaseHeldAnswers()
			for task in tasks {
				_ = try await cancellingValue(of: task)
			}
		}

		/// Every call reports that it isn't finished, although each took some bytes.
		@Test
		func answersThatArriveInPiecesAreReadToTheirEnd() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/a")
				$0.bytesPerAttempt = 5
			}
			let provider = try server.makeProvider()
			let task = Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) }
			let metadata = try await cancellingValue(of: task)
			#expect(metadata.size == 7)
		}

		/// All parts arrive, so the file has the right size, although the server refused one of them.
		@Test
		func writeRefusedInTheMiddleEndsTheUpload() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			server.fail("write", occurrence: 2, .refuse(4))
			await #expect(throws: SFTPError.status(4)) { try await cancellingValue(of: upload(to: "/file", through: provider)) }
			#expect(server.files.paths().isEmpty)
			#expect(server.log(startingWith: "write").count == 4)
			#expect(server.log(startingWith: "synchronize").isEmpty)
			#expect(server.log(startingWith: "close ").isEmpty)
		}

		@Test
		func lossFreesEveryOpenHandle() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/file", String(repeating: "x", count: 100_000))
			}
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			server.fail("write", .hold)
			server.fail("read ", .hold)
			let uploadTask = upload(to: "/new", through: provider)
			let downloadURL = temporaryDirectoryURL.appending(component: "download", directoryHint: .notDirectory)
			let downloadTask = Task { try await provider.downloadFile(from: CloudPath("/file"), to: downloadURL, progress: nil, onTaskCreation: nil) }
			await server.waitForRequests("write", count: 4)
			await server.waitForRequests("read ", count: 1)
			server.cutConnections()
			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: uploadTask) }
			// A download starts over.
			_ = try await cancellingValue(of: downloadTask)
			#expect(server.leaks.isEmpty)
		}

		private func uploadFiles(count: Int, through provider: SFTPCloudProvider) -> Task<Void, Error> {
			let uploads = (0 ..< count).map { upload(to: "/file\($0)", through: provider) }
			return Task {
				for upload in uploads {
					_ = try await upload.value
				}
			}
		}

		// MARK: - Channels

		@Test
		func channelsAreOpenedOneAtATime() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			// Three lookups stay on their channels, so each needs one of its own.
			for occurrence in 1 ... 3 {
				server.fail("lstat /home/a", occurrence: occurrence, .hold)
			}
			server.fail("openChannel", .hold)
			let tasks = (0 ..< 3).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) } }
			await server.waitForRequests("openChannel", count: 2)
			#expect(server.log(startingWith: "openChannel").count == 2)
			server.releaseHeldAnswers(to: "openChannel")
			await server.waitForRequests("lstat /home/a", count: 3)
			server.releaseHeldAnswers()
			for task in tasks {
				_ = try await cancellingValue(of: task)
			}
			#expect(server.log(startingWith: "openChannel").count == 3)
		}

		@Test
		func transfersLeaveOneChannelForEverythingElse() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/small", "small")
			}
			let provider = try server.makeProvider()
			for index in 0 ..< 5 {
				server.fail("write /home/", occurrence: index * 4 + 1, .hold)
			}
			let uploads = uploadFiles(count: 5, through: provider)
			try await releasingOnError(uploads, by: uploads.cancelAndRelease(server)) {
				await server.waitForRequests("write", count: 16)
				let downloadURL = temporaryDirectoryURL.appending(component: "download", directoryHint: .notDirectory)
				let task = Task {
					_ = try await provider.fetchItemList(forFolderAt: .root, withPageToken: nil)
					return try await provider.downloadFile(from: CloudPath("/small"), to: downloadURL, progress: nil, onTaskCreation: nil)
				}
				_ = try await cancellingValue(of: task)
				#expect(server.log(startingWith: "create ").count == 4)
				#expect(server.log(startingWith: "openChannel").count == 5)
			}
			server.releaseHeldAnswers()
			await server.waitForRequests("write", count: 20)
			server.releaseHeldAnswers()
			try await cancellingValue(of: uploads)
		}

		/// The limit shows only when the server refuses a further channel, and by then the uploads must not have taken all of them.
		@Test(arguments: [2, 3, 4])
		func transfersLeaveOneOfFewChannels(count: Int) async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/small")
				$0.maxChannelCount = count
			}
			let provider = try server.makeProvider()
			for occurrence in 1 ... 4 * count {
				server.fail("write /home/", occurrence: occurrence, .hold)
			}
			let uploads = uploadFiles(count: count, through: provider)
			try await releasingOnError(uploads, by: uploads.cancelAndRelease(server)) {
				await server.waitForRequests("write", count: 4 * (count - 1))
				let lookup = Task { try await provider.fetchItemMetadata(at: CloudPath("/small")) }
				_ = try await cancellingValue(of: lookup)
				#expect(server.log(startingWith: "create ").count == count - 1)
			}
			server.releaseHeldAnswers()
			await server.waitForRequests("write", count: 4 * count)
			server.releaseHeldAnswers()
			try await cancellingValue(of: uploads)
			#expect(server.connectionCount == 1)
		}

		/// The second upload has looked up its target and waits for the first one.
		@Test
		func cancelledOperationStopsWaitingForAChannel() async throws {
			let server = SFTPServerFake { $0.maxChannelCount = 2 }
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let runningUpload = upload(to: "/running", through: provider)
			try await releasingOnError(runningUpload, by: server.releasingAnswers) {
				await server.waitForRequests("write", count: 4)
				let waitingUpload = upload(to: "/waiting", through: provider)
				await server.waitForRequests("lstat /home/waiting", count: 1)
				waitingUpload.cancel()
				await #expect(throws: CancellationError.self) { try await cancellingValue(of: waitingUpload) }
				#expect(server.log(startingWith: "create ").count == 1)
				#expect(server.log(startingWith: "removeFile").isEmpty)
			}
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: runningUpload)
		}

		@Test
		func operationThatWasCancelledDuringTheLoginSendsNothing() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			server.fail("login password", .hold)
			let task = Task { try await provider.createFolder(at: CloudPath("/folder")) }
			await server.waitForRequests("login password", count: 1)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.paths().isEmpty)
		}

		/// The change hasn't sent anything, so it can start on a new connection.
		@Test
		func changeThatWaitedForAChannelStartsOverAfterALoss() async throws {
			let server = SFTPServerFake { $0.maxChannelCount = 1 }
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let runningUpload = upload(to: "/running", through: provider)
			await server.waitForRequests("write", count: 4)
			let task = Task { try await provider.createFolder(at: CloudPath("/folder")) }
			// The waiting task makes the connection ask for a second channel.
			await server.waitForRequests("openChannel", count: 2)
			server.cutConnections()
			_ = try await cancellingValue(of: task)
			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: runningUpload) }
			#expect(server.files.paths() == ["/home/folder"])
		}

		/// libssh2 reports the end of one channel with the code of a failed socket.
		@Test
		func endOfAChannelKeepsTheOthers() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let runningUpload = upload(to: "/file", through: provider)
			try await releasingOnError(runningUpload, by: server.releasingAnswers) {
				await server.waitForRequests("write", count: 4)
				for request in ["lstat /home/a", "createFolder"] {
					server.fail(request, .failAfter(LIBSSH2_ERROR_SOCKET_RECV))
				}
				let metadata = try await cancellingValue(of: Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) })
				#expect(metadata.size == 7)
				await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.createFolder(at: CloudPath("/folder")) }
			}
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: runningUpload)
			await server.waitForRequests("closeChannel", count: 2)
			#expect(server.connectionCount == 1)
			#expect(server.leaks.isEmpty)
		}

		@Test
		func endOfAnOpeningChannelKeepsTheOthers() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			server.fail("openChannel", occurrence: 2, .failAfter(LIBSSH2_ERROR_SOCKET_RECV))
			server.fail("lstat /home/a", .hold)
			let tasks = (0 ..< 3).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) } }
			await server.waitForRequests("openChannel", count: 2)
			await server.waitForRequests("lstat /home/a", count: 1)
			server.releaseHeldAnswers()
			for task in tasks {
				_ = try await cancellingValue(of: task)
			}
			#expect(server.connectionCount == 1)
		}

		/// A server can end all idle channels, which libssh2 shows only to the next request on each. The read starts over only once.
		@Test
		func endOfAllIdleChannelsCostsAReadOneRestart() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			server.fail("lstat /home/a", occurrence: 1, .hold)
			server.fail("lstat /home/a", occurrence: 2, .hold)
			let tasks = (0 ..< 2).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) } }
			await server.waitForRequests("lstat /home/a", count: 2)
			server.releaseHeldAnswers()
			for task in tasks {
				_ = try await cancellingValue(of: task)
			}
			server.endOpenChannels()
			#expect(try await provider.fetchItemMetadata(at: CloudPath("/a")).size == 7)
			#expect(server.connectionCount == 1)
			await server.waitForRequests("closeChannel", count: 2)
		}

		@Test(arguments: [LIBSSH2_ERROR_SOCKET_RECV, LIBSSH2_ERROR_SOCKET_SEND])
		func onlyChannelIsReplacedAfterItsEnd(code: Int32) async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/a")
				$0.maxChannelCount = 1
			}
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			server.fail("lstat /home/a", .failAfter(code))
			let task = Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) }
			#expect(try await cancellingValue(of: task).size == 7)
			#expect(server.connectionCount == 1)
		}

		/// The server refuses another channel while the old one is closed. Both answers can arrive in either order, or at once.
		@Test(arguments: [["openChannel", "closeChannel"], ["closeChannel", "openChannel"], [""]])
		func onlyChannelIsReplacedAfterACancellation(releases: [String]) async throws {
			let server = SFTPServerFake { $0.maxChannelCount = 1 }
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let task = upload(to: "/file", through: provider)
			await server.waitForRequests("write", count: 4)
			server.fail("openChannel", .hold)
			server.fail("closeChannel", .hold)
			task.cancel()
			server.releaseHeldAnswers(to: "write")
			await server.waitForRequests("closeChannel", count: 1)
			await server.waitForRequests("openChannel", count: 2)
			for release in releases {
				server.releaseHeldAnswers(to: release)
			}
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			#expect(server.files.paths().isEmpty)
			#expect(server.connectionCount == 1)
		}

		/// libssh2 reports the closing of an open handle on a given up channel like the end of a channel.
		@Test
		func cancelledTransferKeepsTheFreeChannels() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let task = upload(to: "/file", through: provider)
			await server.waitForRequests("write", count: 4)
			// Two lookups at once open two more channels, of which the upload's cleanup uses only one.
			server.fail("lstat /home/a", occurrence: 1, .hold)
			server.fail("lstat /home/a", occurrence: 2, .hold)
			let lookups = (0 ..< 2).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) } }
			await server.waitForRequests("lstat /home/a", count: 2)
			server.releaseHeldAnswers(to: "lstat")
			for lookup in lookups {
				_ = try await cancellingValue(of: lookup)
			}
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			await server.waitForRequests("closeChannel", count: 1)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
			#expect(server.log(startingWith: "openChannel").count == 3)
			#expect(server.log(startingWith: "endOfFile").count == 1)
		}

		@Test
		func damagedPacketEndsTheConnection() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			server.fail("createFolder", .failAfter(LIBSSH2_ERROR_INVALID_MAC))
			await #expect(throws: CloudProviderError.noInternetConnection) { try await provider.createFolder(at: CloudPath("/folder")) }
			#expect(server.openConnectionCount == 0)
			#expect(server.leaks.isEmpty)
		}

		@Test(arguments: [1, 2])
		func worksWithTheChannelsThatTheServerAllows(count: Int) async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/small", "small")
				$0.maxChannelCount = count
			}
			let provider = try server.makeProvider()
			let uploads = (0 ..< 3).map { upload(to: "/file\($0)", through: provider) }
			let lookups = (0 ..< 3).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/small")) } }
			for task in uploads + lookups {
				_ = try await cancellingValue(of: task)
			}
			#expect(server.files.paths() == ["/home/file0", "/home/file1", "/home/file2", "/home/small"])
			#expect(server.connectionCount == 1)
		}

		/// The channel may be in the middle of a write, so nothing but its end is sent on it.
		@Test
		func cancelledTransferGivesUpItsChannel() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			server.fail("write", .hold)
			let task = upload(to: "/file", through: provider)
			await server.waitForRequests("write", count: 4)
			task.cancel()
			server.releaseHeldAnswers()
			await #expect(throws: CancellationError.self) { try await cancellingValue(of: task) }
			await server.waitForRequests("closeChannel", count: 1)
			#expect(server.log(startingWith: "close ").isEmpty)
			#expect(server.log(startingWith: "synchronize").isEmpty)
			#expect(server.files.paths().isEmpty)
			#expect(server.leaks.isEmpty)
			#expect(server.connectionCount == 1)
		}

		// MARK: - Time Limits

		@Test
		func callWithoutAnswerEndsTheConnectionThoughOtherChannelsReceive() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			_ = try await provider.fetchItemMetadata(at: .root)
			server.fail("createFolder", .silence)
			let task = Task { try await provider.createFolder(at: CloudPath("/folder")) }
			await server.waitForRequests("createFolder", count: 1)
			for _ in 0 ..< 6 {
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
				clock.advance(by: .seconds(9))
			}
			#expect(server.openConnectionCount == 1)
			clock.advance(by: .seconds(6))
			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: task) }
			#expect(server.openConnectionCount == 0)
		}

		/// A delete isn't repeated, so only the check can notice the dead connection in time.
		@Test
		func silentConnectionIsCheckedBeforeTheNextOperation() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
			clock.advance(by: .seconds(11))
			server.fail("stat /home", .silence)
			let task = Task { try await provider.deleteFile(at: CloudPath("/a")) }
			await clock.waitForSleeper(lasting: .seconds(5))
			clock.advance(by: .seconds(5))
			_ = try await cancellingValue(of: task)
			#expect(server.log(startingWith: "removeFile") == ["removeFile /home/a"])
			#expect(server.connectionCount == 2)
			#expect(server.files.paths().isEmpty)
		}

		@Test
		func concurrentOperationsShareTheLoginAndTheCheck() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			for _ in 0 ..< 2 {
				let tasks = (0 ..< 4).map { _ in Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) } }
				for task in tasks {
					_ = try await cancellingValue(of: task)
				}
				clock.advance(by: .seconds(11))
			}
			#expect(server.connectionCount == 1)
			// Once at the login and once for the check.
			#expect(server.log(startingWith: "stat /home").count == 2)
		}

		@Test
		func connectionInUseIsNotChecked() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			server.fail("write", .hold)
			let task = upload(to: "/file", through: provider)
			await server.waitForRequests("write", count: 4)
			clock.advance(by: .seconds(11))
			_ = try await cancellingValue(of: Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) })
			#expect(server.log(startingWith: "stat /home").count == 1)
			server.releaseHeldAnswers()
			_ = try await cancellingValue(of: task)
		}

		@Test
		func endedConnectionIsReplaced() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
			server.cutConnections()
			await server.waitUntil { $0.openConnectionCount == 0 }
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
			#expect(server.connectionCount == 2)
		}

		@Test
		func releasingTheProviderClosesTheConnection() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			do {
				let provider = try server.makeProvider()
				_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
				#expect(server.openConnectionCount == 1)
			}
			await server.waitUntil { $0.openConnectionCount == 0 }
			#expect(server.openConnectionCount == 0)
		}

		/// The request leaves only after 50 of its 60 seconds, which then start again.
		@Test
		func timeOfACallStartsOnceItsRequestIsSent() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			_ = try await provider.fetchItemMetadata(at: CloudPath("/a"))
			server.fail("createFolder", .hold)
			server.holdWrites()
			let task = Task { try await provider.createFolder(at: CloudPath("/folder")) }
			try await releasingOnError(task, by: server.releasingAnswers) {
				await server.waitUntil { $0.isHoldingAWrite }
				clock.advance(by: .seconds(50))
				server.releaseWrites()
				await server.waitForRequests("createFolder", count: 1)
				// The lookup leaves only after the connection has noticed that the first request was sent.
				_ = try await cancellingValue(of: Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) })
				clock.advance(by: .seconds(50))
				await clock.waitForSleeper(lasting: .seconds(10))
				#expect(server.openConnectionCount == 1)
			}
			server.releaseHeldAnswers()
			try await cancellingValue(of: task)
		}

		/// Each request of a listing has its own 60 seconds, so a slow server can list a large folder.
		@Test
		func timeOfAListingStartsWithEachRequest() async throws {
			let server = SFTPServerFake { state in
				for index in 0 ..< 10 {
					state.files.addFile("/home/\(index)")
				}
			}
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			for occurrence in 1 ... 2 {
				server.fail("readFolder", occurrence: occurrence, .hold)
			}
			let task = Task { try await provider.fetchItemListExhaustively(forFolderAt: .root) }
			try await releasingOnError(task, by: server.releasingAnswers) {
				for count in 1 ... 2 {
					await server.waitForRequests("readFolder", count: count)
					// The lookup leaves only after the connection has noticed that the request was sent.
					_ = try await cancellingValue(of: Task { try await provider.fetchItemMetadata(at: CloudPath("/0")) })
					clock.advance(by: .seconds(40))
					if count == 2 {
						await clock.waitForSleeper(lasting: .seconds(20))
					}
					server.releaseHeldAnswers()
				}
			}
			#expect(try await cancellingValue(of: task).items.count == 10)
			#expect(server.connectionCount == 1)
		}

		@Test
		func requestThatIsNeverSentEndsTheConnection() async throws {
			let server = SFTPServerFake()
			let clock = SSHClockFake()
			let provider = try server.makeProvider(timing: clock.timing)
			_ = try await provider.fetchItemMetadata(at: .root)
			server.holdWrites()
			let task = Task { try await provider.createFolder(at: CloudPath("/folder")) }
			await server.waitUntil { $0.isHoldingAWrite }
			clock.advance(by: .seconds(60))
			await #expect(throws: CloudProviderError.noInternetConnection) { try await cancellingValue(of: task) }
			#expect(server.openConnectionCount == 0)
		}

		/// Too many bytes wait to be sent, so libssh2 isn't even called for the operation.
		@Test
		func callThatNeverStartsEndsTheConnection() async throws {
			let server = SFTPServerFake()
			let clock = SSHClockFake()
			let connection = try server.makeConnection(timing: clock.timing)
			try await connection.open(SFTPServerFake.credential())
			server.fail("lstat /home", .hold)
			let lookup = Task {
				try await connection.withChannel(for: .request) { try await $0.attributes(ofItemAt: Array("/home".utf8), followsLink: false) }
			}
			await server.waitForRequests("lstat /home", count: 1)
			server.holdWrites()
			server.releaseHeldAnswers(afterServerRequests: 17)
			_ = try await cancellingValue(of: lookup)
			// Only then has the connection noticed that the lookup was sent, which starts the time again.
			await server.waitUntil { $0.isHoldingAWrite }
			let hasStarted = OSAllocatedUnfairLock(initialState: false)
			let task = Task {
				try await connection.call { _ -> SSHCallResult<Void> in
					hasStarted.withLock { $0 = true }
					return .success(())
				}
			}
			// The connection counts as busy once the call is queued.
			let later = clock.timing.now() + .seconds(20)
			await server.waitUntil { _ in connection.usability(at: later) == .usable }
			clock.advance(by: .seconds(60))
			await #expect(throws: SSHConnectionLoss.self) { try await cancellingValue(of: task) }
			#expect(!hasStarted.withLock { $0 })
		}

		// MARK: - Memory

		/// Nobody asks for the bytes, so they stay in the buffer.
		@Test
		func readingPausesWhileReceivedBytesAreUnused() async throws {
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			server.withState { $0.flood = .unusedBytes }
			// Ends the read that already waits.
			server.sendBytes()
			try await expectFloodEnds(server)
		}

		/// The server takes no answer, so they stay in the queue.
		@Test
		func readingPausesWhileAnswersToTheServerAreUnsent() async throws {
			let server = SFTPServerFake()
			// The clock stands still, so no time limit can end the connection.
			let provider = try server.makeProvider(timing: SSHClockFake().timing)
			_ = try await provider.fetchItemMetadata(at: .root)
			server.holdWrites()
			server.withState { $0.flood = .requests }
			let task = Task { try await provider.fetchItemMetadata(at: .root) }
			server.sendBytes()
			try await expectFloodEnds(server)
			server.cutConnections()
			server.withState { $0.flood = nil }
			server.releaseWrites()
			_ = try await cancellingValue(of: task)
			#expect(server.connectionCount == 2)
		}

		private func expectFloodEnds(_ server: SFTPServerFake) async throws {
			let limit = 1024 * 1024
			await server.waitUntil { $0.floodedByteCount > limit }
			try await Task.sleep(for: .milliseconds(100))
			#expect(server.floodedByteCount < 2 * limit)
		}

		/// The packets come before the server has proven its identity, and libssh2 keeps each of them.
		@Test
		func libssh2MayNotFillTheMemory() throws {
			let socket = SSHSocket()
			let session = try LibSSH2Session(socket: socket)
			#expect(session.allocatedByteCount > 0)
			socket.didReceive(Data("SSH-2.0-Test\r\n".utf8))
			// A length, 4 bytes of padding and a type that libssh2 doesn't know.
			let packet = Data([0, 0, 0x7F, 0xFC, 4, 99]) + Data(count: 0x7FFA)
			var receivedByteCount = 0
			while !socket.hasFailed, receivedByteCount < 4 * LibSSH2Session.maxAllocatedByteCount {
				socket.didReceive(packet)
				receivedByteCount += packet.count
				_ = session.handshake()
			}
			#expect(socket.hasFailed)
			#expect(session.allocatedByteCount <= LibSSH2Session.maxAllocatedByteCount)
			#expect(receivedByteCount > LibSSH2Session.maxAllocatedByteCount / 2)
			socket.isLost = true
			while session.free() == LIBSSH2_ERROR_EAGAIN {}
			#expect(session.allocatedByteCount == 0)
		}

		// MARK: - Host Key

		@Test
		func changedHostKeyDuringARenewalEndsEveryOperation() async throws {
			let server = SFTPServerFake {
				$0.files.addFile("/home/a")
				$0.files.addFile("/home/b")
			}
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			server.fail("lstat /home/a", .silence)
			let pendingTask = Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) }
			await server.waitForRequests("lstat /home/a", count: 1)
			server.fail("lstat /home/b", .changeHostKey)
			await #expect(throws: SFTPError.hostKeyMismatch) { try await provider.fetchItemMetadata(at: CloudPath("/b")) }
			await #expect(throws: SFTPError.hostKeyMismatch) { try await cancellingValue(of: pendingTask) }
			#expect(server.openConnectionCount == 0)
			#expect(server.leaks.isEmpty)
		}

		/// No call gets its answer together with the key, so none can tell the connection to compare it.
		@Test
		func changedHostKeyEndsTheConnectionWithoutAnAnswer() async throws {
			let server = SFTPServerFake { $0.files.addFile("/home/a") }
			let provider = try server.makeProvider()
			_ = try await provider.fetchItemMetadata(at: .root)
			server.fail("lstat /home/a", .changeHostKey)
			server.fail("lstat /home/a", .silence)
			let task = Task { try await provider.fetchItemMetadata(at: CloudPath("/a")) }
			await #expect(throws: SFTPError.hostKeyMismatch) { try await cancellingValue(of: task) }
			#expect(server.openConnectionCount == 0)
		}
	}
}

private extension Task where Success == Void, Failure == Error {
	func cancelAndRelease(_ server: SFTPServerFake) -> @Sendable () -> Void {
		return {
			cancel()
			server.releaseHeldAnswers()
		}
	}
}
