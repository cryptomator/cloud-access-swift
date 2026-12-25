//
//  SFTPUploadRandomTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import Testing
@testable import CryptomatorCloudAccessCore
@testable import CryptomatorCloudAccessSFTP

extension UnitTests {
	final class SFTPUploadRandomTests {
		private static let runCount = 2000
		private let temporaryDirectoryURL: URL

		init() throws {
			self.temporaryDirectoryURL = try makeTemporaryDirectory()
		}

		deinit {
			removeItemRecordingFailure(at: temporaryDirectoryURL)
		}

		/// Uploads a file again and again while the commit's requests get lost, run late, are cut in half or refused, and while another client changes the folder. The runs are the same each time, so a failure can be repeated.
		@Test
		func commitKeepsItsPromises() async throws {
			let localURL = try makeLocalFile(in: temporaryDirectoryURL, content: UploadRun.newContent)
			let server = SFTPServerFake()
			let provider = try server.makeProvider()
			var random = SplitMix64(state: 11)
			var outcomes = [UploadOutcome: Int]()
			var falseSuccessCount = 0
			for index in 0 ..< SFTPUploadRandomTests.runCount {
				let run = UploadRun(random: SplitMix64(state: random.next()))
				server.withState { run.prepare(&$0) }
				let outcome: UploadOutcome
				do {
					_ = try await provider.uploadFile(from: localURL, to: CloudPath("/file"), replaceExisting: run.replacesExisting, progress: nil, onTaskCreation: nil)
					outcome = .success
				} catch CloudProviderError.itemAlreadyExists {
					outcome = .itemAlreadyExists
				} catch CloudProviderError.noInternetConnection {
					outcome = .noInternetConnection
				} catch {
					outcome = .refused
				}
				server.withState { run.stopFaults(&$0) }
				server.finishLateActions()
				outcomes[outcome, default: 0] += 1
				if outcome == .success, !run.wasPlaced {
					falseSuccessCount += 1
				}
				let violations = run.violations(outcome, server.files)
				#expect(violations.isEmpty, "Run \(index), \(outcome): \(violations)")
				// After a loss, the upload only looks.
				let logAfterLoss = server.operationLog(afterConnectionWith: "close")
				#expect(logAfterLoss.allSatisfy { $0.hasPrefix("lstat") }, "Run \(index): \(logAfterLoss)")
				server.clearLog()
			}
			// Every outcome must have been met often enough to say something.
			#expect(outcomes.count == 4 && outcomes.values.allSatisfy { $0 > 30 }, "\(outcomes)")
			#expect(falseSuccessCount < 10)
			#expect(server.leaks.isEmpty)
		}
	}
}

private enum UploadOutcome {
	case success
	case itemAlreadyExists
	case noInternetConnection
	case refused
}

/// One upload with its random faults, and what happened meanwhile. Only the server uses it while the upload runs.
private final class UploadRun: @unchecked Sendable {
	static let target = "/home/file"
	static let newContent = "new content"
	/// As long as the new content.
	static let similarOldContent = "old content"

	let replacesExisting: Bool
	private let supportsReplace: Bool
	private let oldContent: String?
	private let looksLikeNew: Bool
	private let lossRate: Double
	private let refusalRate: Double
	private let otherClientRate: Double
	private var random: SplitMix64
	private var isCommitting = false
	private(set) var wasPlaced = false
	private var didOtherClientAct = false
	private var wasTemporaryFileDeleted = false
	private var lackedACompleteVersion = false
	private var lastTargetContent: String?
	private var replacedAnotherFile = false

	init(random: SplitMix64) {
		var random = random
		self.replacesExisting = Double.random(in: 0 ..< 1, using: &random) < 0.7
		self.supportsReplace = Bool.random(using: &random)
		self.looksLikeNew = Bool.random(using: &random)
		let hasOldFile = replacesExisting && Double.random(in: 0 ..< 1, using: &random) < 0.85
		self.oldContent = hasOldFile ? (looksLikeNew ? UploadRun.similarOldContent : "old") : nil
		self.lossRate = [0, 0.1, 0.3, 0.5].randomElement(using: &random) ?? 0
		self.refusalRate = [0, 0, 0, 0.2].randomElement(using: &random) ?? 0
		self.otherClientRate = [0, 0, 0.2, 0.4].randomElement(using: &random) ?? 0
		self.random = random
	}

	func prepare(_ state: inout SFTPServerFake.State) {
		state.files = SFTPFileSystemFake()
		state.files.addFolder("/home")
		if let oldContent {
			state.files.addFile(UploadRun.target, oldContent, time: looksLikeNew ? state.files.time : 500)
		}
		state.supportsReplace = supportsReplace
		state.chooseFault = { self.chooseFault(for: $0) }
		state.didRun = { self.observe($0) }
	}

	func stopFaults(_ state: inout SFTPServerFake.State) {
		state.chooseFault = nil
	}

	private func chooseFault(for request: String) -> SFTPFault? {
		// The temporary file is complete once it is closed.
		if request.hasPrefix("close /home/.cryptomator") {
			isCommitting = true
			return nil
		}
		guard isCommitting, ["rename", "replace", "lstat", "removeFile"].contains(where: request.hasPrefix) else {
			return nil
		}
		let value = Double.random(in: 0 ..< 1, using: &random)
		if value < lossRate {
			return [SFTPFault.cutBefore, .cutAfter, .runAfterReconnect, .cutInMiddleOfRename].randomElement(using: &random)
		}
		if value < lossRate + refusalRate {
			return .refuse(Bool.random(using: &random) ? 3 : 4)
		}
		if value < lossRate + refusalRate + otherClientRate {
			return .otherClient(makeOtherClientAction())
		}
		return nil
	}

	private func makeOtherClientAction() -> @Sendable (inout SFTPFileSystemFake) -> Void {
		let choice = Int.random(in: 0 ..< 6, using: &random)
		return { files in
			self.didOtherClientAct = true
			switch choice {
			case 0:
				files.remove(UploadRun.target)
				files.addFile(UploadRun.target, "other content")
			case 1:
				files.remove(UploadRun.target)
				files.addFile(UploadRun.target, "by a second")
			case 2:
				files.remove(UploadRun.target)
			case 3 where files.nodes[Array(UploadRun.target.utf8)] == nil:
				files.addFolder(UploadRun.target)
			case 4:
				self.wasTemporaryFileDeleted = true
				files.removeTemporaryFiles()
			default:
				self.wasTemporaryFileDeleted = true
				files.remove("/home")
			}
		}
	}

	private func observe(_ files: SFTPFileSystemFake) {
		let targetContent = files.content(UploadRun.target)
		wasPlaced = wasPlaced || targetContent == UploadRun.newContent
		if !replacesExisting, let lastTargetContent, lastTargetContent != UploadRun.newContent, targetContent == UploadRun.newContent {
			replacedAnotherFile = true
		}
		lastTargetContent = targetContent
		if isCommitting, !didOtherClientAct, oldContent != nil, !hasCompleteVersion(files) {
			lackedACompleteVersion = true
		}
	}

	private func hasCompleteVersion(_ files: SFTPFileSystemFake) -> Bool {
		let contents = files.contents
		return contents.contains(UploadRun.newContent) || oldContent.map(contents.contains) == true
	}

	func violations(_ outcome: UploadOutcome, _ files: SFTPFileSystemFake) -> [String] {
		var violations = [String]()
		let content = files.content(UploadRun.target)
		if outcome == .success, !wasPlaced, !wasTemporaryFileDeleted {
			violations.append("success without the file in place")
		}
		if outcome == .itemAlreadyExists, wasPlaced {
			violations.append("its own file was reported as existing")
		}
		if lackedACompleteVersion {
			violations.append("a moment without a complete version")
		}
		if replacedAnotherFile {
			violations.append("another client's file was replaced without being asked to")
		}
		guard !didOtherClientAct else {
			return violations
		}
		if outcome == .success, content != UploadRun.newContent {
			violations.append("success, but the target holds \(content ?? "nothing")")
		}
		if outcome == .refused || outcome == .itemAlreadyExists, let oldContent, !files.nodes.values.contains(where: { $0.data == Data(oldContent.utf8) }) {
			violations.append("a refusal, but the old file is gone")
		}
		return violations
	}
}
