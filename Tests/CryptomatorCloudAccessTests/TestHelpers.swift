//
//  TestHelpers.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 17.11.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CryptomatorCloudAccessTestSupport
import Foundation
import os
import Testing
@testable import CryptomatorCloudAccessCore

// MARK: - Tasks

/// The deadline of a `DispatchSemaphore` wait for a step that the test expects to happen.
func testWaitDeadline() -> DispatchTime {
	return .now() + testWaitTimeout / .seconds(1)
}

/// Cancels a task from a request handler, once the test stored the task.
final class TaskCanceller<Value: Sendable>: Sendable {
	private let task = OSAllocatedUnfairLock<Task<Value, Error>?>(initialState: nil)
	private let taskStored = DispatchSemaphore(value: 0)

	func start(_ operation: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
		let task = Task {
			try await operation()
		}
		self.task.withLock { $0 = task }
		taskStored.signal()
		return task
	}

	func cancel() {
		_ = taskStored.wait(timeout: testWaitDeadline())
		task.withLock { $0 }?.cancel()
	}
}

/**
 Waits for the value of a task that the test started.

 If the task doesn't finish within the timeout, it is cancelled and given up to 5 seconds to finish, which makes it less likely to send requests during later tests. The test then fails instead of hanging the test run, and `UnfinishedTaskError` is thrown. Every timer of the call runs out when `sleep` returns, and never if it throws.
 */
func cancellingValue<Value: Sendable>(of task: Task<Value, Error>, timeout: Duration = testWaitTimeout, sleep: @escaping @Sendable (Duration) async throws -> Void = taskSleep(for:), sourceLocation: SourceLocation = #_sourceLocation) async throws -> Value {
	if let result = await result(of: task, timeout: timeout, sleep: sleep) {
		return try result.get()
	}
	task.cancel()
	_ = await result(of: task, timeout: .seconds(5), sleep: sleep)
	let error = UnfinishedTaskError(timeout: timeout)
	Issue.record(Comment(rawValue: error.description), sourceLocation: sourceLocation)
	throw error
}

/// Runs `body` while `task` waits to be released. If `body` throws, it calls `release` and waits for the task before rethrowing. Otherwise the task would run on into a later test, which its timed-out wait would fail.
func releasingOnError<Value>(_ task: Task<some Sendable, Error>, by release: @Sendable () -> Void, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Value) async throws -> Value {
	do {
		return try await body()
	} catch {
		release()
		_ = try? await cancellingValue(of: task, sourceLocation: sourceLocation)
		throw error
	}
}

/// Runs `body` like the closure overload, fulfilling `release` if `body` throws.
func releasingOnError<Value>(_ task: Task<some Sendable, Error>, by release: TestSignal, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Value) async throws -> Value {
	return try await releasingOnError(task, by: release.fulfill, sourceLocation: sourceLocation, body)
}

// MARK: - Signals

/**
 A step of a test that the test waits for, which code on any thread or task can signal.

 It fails the test when it is fulfilled more often than expected, unless it allows over-fulfillment. The timeout of `wait(timeout:)` runs out when `sleep` returns, and never if it throws. The window of `expectNoFulfillment(within:)` ends either way.
 */
final class TestSignal: Sendable {
	private struct Waiter {
		let id: UUID
		let continuation: CheckedContinuation<Bool, Never>
		var timer: Task<Void, Never>?
	}

	private struct State {
		var fulfillmentCount = 0
		var waiters: [Waiter] = []
	}

	let expectedCount: Int
	let allowsOverFulfillment: Bool
	private let name: String
	private let sleep: @Sendable (Duration) async throws -> Void
	private let sourceLocation: SourceLocation
	private let state = OSAllocatedUnfairLock(initialState: State())

	init(_ name: String, expectedCount: Int = 1, allowsOverFulfillment: Bool = false, sleep: @escaping @Sendable (Duration) async throws -> Void = taskSleep(for:), sourceLocation: SourceLocation = #_sourceLocation) {
		self.name = name
		self.expectedCount = expectedCount
		self.allowsOverFulfillment = allowsOverFulfillment
		self.sleep = sleep
		self.sourceLocation = sourceLocation
	}

	var fulfillmentCount: Int {
		return state.withLock { $0.fulfillmentCount }
	}

	func fulfill() {
		let (fulfillmentCount, waiters) = state.withLock { state in
			state.fulfillmentCount += 1
			guard state.fulfillmentCount >= expectedCount else {
				return (state.fulfillmentCount, [Waiter]())
			}
			defer { state.waiters = [] }
			return (state.fulfillmentCount, state.waiters)
		}
		for waiter in waiters {
			waiter.timer?.cancel()
			waiter.continuation.resume(returning: true)
		}
		if fulfillmentCount > expectedCount, !allowsOverFulfillment {
			Issue.record("\"\(name)\" was fulfilled \(fulfillmentCount) times, more than the expected \(expectedCount)", sourceLocation: sourceLocation)
		}
	}

	/// Returns once the signal was fulfilled the expected number of times, and fails the test if the timeout runs out first.
	func wait(timeout: Duration = testWaitTimeout, sourceLocation: SourceLocation = #_sourceLocation) async {
		let id = UUID()
		let isFulfilled = await withCheckedContinuation { continuation in
			let isFulfilled = state.withLock { state in
				guard state.fulfillmentCount < expectedCount else {
					return true
				}
				state.waiters.append(Waiter(id: id, continuation: continuation))
				return false
			}
			guard !isFulfilled else {
				continuation.resume(returning: true)
				return
			}
			let timer = Task {
				guard await (try? self.sleep(timeout)) != nil else {
					return
				}
				let waiter = self.state.withLock { state in
					state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
				}
				waiter?.continuation.resume(returning: false)
			}
			let isWaiting = state.withLock { state in
				guard let index = state.waiters.firstIndex(where: { $0.id == id }) else {
					return false
				}
				state.waiters[index].timer = timer
				return true
			}
			if !isWaiting {
				timer.cancel()
			}
		}
		if !isFulfilled {
			Issue.record("\"\(name)\" was fulfilled \(fulfillmentCount) of \(expectedCount) times within \(timeout)", sourceLocation: sourceLocation)
		}
	}

	/// Fails the test if the signal was fulfilled between its creation and the end of the window. A fulfillment after the window doesn't fail it.
	func expectNoFulfillment(within window: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
		try? await sleep(window)
		let fulfillmentCount = fulfillmentCount
		if fulfillmentCount > 0 {
			Issue.record("\"\(name)\" was fulfilled \(fulfillmentCount) times, but must not be fulfilled within \(window)", sourceLocation: sourceLocation)
		}
	}
}

/// A step that a task waits for until the test opens it. Its wait has no timeout. A task that the test keeps suspended while it checks that a call returns therefore waits on a `TestSignal`, so that a call that waits for the task fails instead of hanging the run, and the test checks that call in `releasingOnError(_:by:_:)`.
final class Gate: Sendable {
	private let state = OSAllocatedUnfairLock(initialState: (isOpen: false, waiters: [CheckedContinuation<Void, Never>]()))

	func wait() async {
		await withCheckedContinuation { continuation in
			let isOpen = state.withLock { state in
				if !state.isOpen {
					state.waiters.append(continuation)
				}
				return state.isOpen
			}
			if isOpen {
				continuation.resume()
			}
		}
	}

	func open() {
		let waiters = state.withLock { state in
			state.isOpen = true
			defer { state.waiters = [] }
			return state.waiters
		}
		for waiter in waiters {
			waiter.resume()
		}
	}
}

// MARK: - Random Numbers

/// A generator with a fixed seed, so that a failure can be repeated.
struct SplitMix64: RandomNumberGenerator {
	var state: UInt64

	mutating func next() -> UInt64 {
		state &+= 0x9E37_79B9_7F4A_7C15
		var value = state
		value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
		value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
		return value ^ (value >> 31)
	}
}

// MARK: - Temporary Files

func appendToLocalFile(at url: URL, content: String) throws {
	let fileHandle = try FileHandle(forWritingTo: url)
	defer {
		try? fileHandle.close()
	}
	try fileHandle.seekToEnd()
	try fileHandle.write(contentsOf: Data(content.utf8))
}

func truncateLocalFile(at url: URL, toLength length: UInt64) throws {
	let fileHandle = try FileHandle(forWritingTo: url)
	defer {
		try? fileHandle.close()
	}
	try fileHandle.truncate(atOffset: length)
}

// MARK: - Memory

/// Creates a 64 MiB file in the folder, runs an operation on it, and expects that the process's memory has grown by less than half of the file's size when the operation returns. The caller's autorelease pool hasn't drained by then, so the memory still holds everything that the operation autoreleased outside a pool of its own.
func expectFileNotKeptInMemory(in directoryURL: URL, sourceLocation: SourceLocation = #_sourceLocation, by operation: (URL) throws -> Void) throws {
	let fileLength = 64 * 1024 * 1024
	let fileURL = try makeLocalFile(in: directoryURL, named: "large", data: Data())
	// The file is extended instead of written from a `Data` of its size, whose memory could raise the first measurement.
	try truncateLocalFile(at: fileURL, toLength: UInt64(fileLength))
	let footprint = try memoryFootprint()

	try operation(fileURL)

	#expect(try memoryFootprint() - footprint < fileLength / 2, sourceLocation: sourceLocation)
}

/// Returns the memory of this process that iOS counts against its limit.
func memoryFootprint() throws -> Int {
	var info = task_vm_info_data_t()
	var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
	let result = withUnsafeMutablePointer(to: &info) { pointer in
		pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
			task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
		}
	}
	try #require(result == KERN_SUCCESS)
	return Int(info.phys_footprint)
}

// MARK: - Library

/// Hands out a fixed token and runs a hook before handing out the token of one call, i.e., before that request is sent.
final class HookedTokenSource: BearerTokenSource {
	private let state = OSAllocatedUnfairLock<(callCount: Int, hooks: [Int: @Sendable () async throws -> Void])>(initialState: (0, [:]))

	func setHook(atCall call: Int, _ hook: @escaping @Sendable () async throws -> Void) {
		state.withLock { $0.hooks[call] = hook }
	}

	func accessToken() async throws -> String {
		let hook = state.withLock { state in
			state.callCount += 1
			return state.hooks.removeValue(forKey: state.callCount)
		}
		try await hook?()
		return "TOKEN"
	}

	func refresh(rejecting accessToken: String) async throws -> String {
		return "TOKEN"
	}
}

/// Expects the settings that `HTTPClientSupport.hardened` and `hardenedBackground` give a configuration: no cache, no credential storage and no shared cookies.
func expectHardened(_ configuration: URLSessionConfiguration, sourceLocation: SourceLocation = #_sourceLocation) {
	#expect(configuration.urlCache == nil, sourceLocation: sourceLocation)
	#expect(configuration.urlCredentialStorage == nil, sourceLocation: sourceLocation)
	#expect(configuration.httpCookieStorage != nil, sourceLocation: sourceLocation)
	#expect(!(configuration.httpCookieStorage === HTTPCookieStorage.shared), sourceLocation: sourceLocation)
}

/// The files with a UUID name in the process's temporary folder, like the temporary files of the parts of an upload. It leaves out the folders of the library's objects, which lie there too.
func uuidNamedTemporaryFiles() throws -> Set<String> {
	let urls = try FileManager.default.contentsOfDirectory(at: ProcessTemporaryDirectory.shared.directoryURL(), includingPropertiesForKeys: [.isRegularFileKey])
	return try Set(urls.filter { try UUID(uuidString: $0.lastPathComponent) != nil && $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }.map(\.lastPathComponent))
}

func assertThrowsCancellationErrorInCancelledTask(_ provider: CloudProvider, sourceLocation: SourceLocation = #_sourceLocation) async {
	let cloudPath = CloudPath("/foo")
	let otherCloudPath = CloudPath("/bar")
	let localURL = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .notDirectory)
	let operations: [(String, @Sendable () async throws -> Void)] = [
		("fetchItemMetadata", { _ = try await provider.fetchItemMetadata(at: cloudPath) }),
		("fetchItemList", { _ = try await provider.fetchItemList(forFolderAt: cloudPath, withPageToken: nil) }),
		("downloadFile", { _ = try await provider.downloadFile(from: cloudPath, to: localURL, progress: nil, onTaskCreation: nil) }),
		("uploadFile", { _ = try await provider.uploadFile(from: localURL, to: cloudPath, replaceExisting: true, progress: nil, onTaskCreation: nil) }),
		("createFolder", { try await provider.createFolder(at: cloudPath) }),
		("deleteFile", { try await provider.deleteFile(at: cloudPath) }),
		("deleteFolder", { try await provider.deleteFolder(at: cloudPath) }),
		("moveFile", { try await provider.moveFile(from: cloudPath, to: otherCloudPath) }),
		("moveFolder", { try await provider.moveFolder(from: cloudPath, to: otherCloudPath) })
	]
	for (name, operation) in operations {
		await #expect(throws: CancellationError.self, "\(name)", sourceLocation: sourceLocation) {
			try await cancellingValue(of: cancelledTask(operation), sourceLocation: sourceLocation)
		}
	}
	#expect(!FileManager.default.fileExists(atPath: localURL.path), sourceLocation: sourceLocation)
}
