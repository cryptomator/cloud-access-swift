//
//  SMBCrypto.swift
//  CryptomatorCloudAccessCore
//
//  Created by Tobias Hagemann on 25.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import CommonCrypto
import CryptoKit
import Foundation

/// The algorithms of SMB and NTLM that CryptoKit doesn't have, or not under the names that the protocols use.
enum SMBCrypto {
	static let blockSize = kCCBlockSizeAES128

	/// Compares without returning early, so that the duration doesn't tell how many bytes of a tag are right.
	static func isEqualInConstantTime(_ lhs: Data, _ rhs: Data) -> Bool {
		guard lhs.count == rhs.count else {
			return false
		}
		return lhs.withUnsafeBytes { lhs in
			rhs.withUnsafeBytes { rhs in
				guard let lhsAddress = lhs.baseAddress, let rhsAddress = rhs.baseAddress else {
					return true
				}
				return timingsafe_bcmp(lhsAddress, rhsAddress, lhs.count) == 0
			}
		}
	}

	static func hmacMD5(key: Data, _ message: Data) -> Data {
		return Data(HMAC<Insecure.MD5>.authenticationCode(for: message, using: SymmetricKey(data: key)))
	}

	static func rc4(key: Data, _ data: Data) -> Data {
		var output = Data(count: data.count)
		let status = output.withUnsafeMutableBytes { output in
			data.withUnsafeBytes { data in
				key.withUnsafeBytes { key in
					CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmRC4), 0, key.baseAddress, key.count, nil, data.baseAddress, data.count, output.baseAddress, output.count, nil)
				}
			}
		}
		precondition(status == kCCSuccess, "RC4 failed with status \(status)")
		return output
	}

	/// Derives a 128-bit key with SP 800-108 in counter mode with HMAC-SHA256, as MS-SMB2 3.1.4.2 defines it. The label and the context include their terminating NUL, if they have one.
	static func deriveKey(from key: Data, label: Data, context: Data) -> Data {
		var writer = SMBByteWriter()
		writer.appendBigEndian(UInt32(1))
		writer.append(label)
		writer.append(UInt8(0))
		writer.append(context)
		writer.appendBigEndian(UInt32(128))
		return Data(HMAC<SHA256>.authenticationCode(for: writer.data, using: SymmetricKey(data: key)).prefix(16))
	}

	/// MD4 of RFC 1320, which the NTLM password hash is defined with. CommonCrypto's own is deprecated.
	static func md4(_ message: Data) -> Data {
		var padded = message
		padded.append(0x80)
		padded.append(Data(count: (120 - padded.count % 64) % 64))
		withUnsafeBytes(of: (UInt64(message.count) * 8).littleEndian) { padded.append(contentsOf: $0) }
		var state: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
		padded.withUnsafeBytes { bytes in
			for blockOffset in stride(from: 0, to: bytes.count, by: 64) {
				let words = (0 ..< 16).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: blockOffset + $0 * 4, as: UInt32.self)) }
				processMD4Block(words, state: &state)
			}
		}
		return state.reduce(into: Data()) { data, word in withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) } }
	}

	private static func processMD4Block(_ words: [UInt32], state: inout [UInt32]) {
		let rounds: [(order: [Int], shifts: [UInt32])] = [
			(Array(0 ..< 16), [3, 7, 11, 19]),
			([0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15], [3, 5, 9, 13]),
			([0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15], [3, 9, 11, 15])
		]
		var (a, b, c, d) = (state[0], state[1], state[2], state[3])
		for (round, (order, shifts)) in rounds.enumerated() {
			for (step, wordIndex) in order.enumerated() {
				let mixed: UInt32 = switch round {
				case 0: (b & c) | (~b & d)
				case 1: ((b & c) | (b & d) | (c & d)) &+ 0x5A82_7999
				default: (b ^ c ^ d) &+ 0x6ED9_EBA1
				}
				let sum = a &+ mixed &+ words[wordIndex]
				let shift = shifts[step % 4]
				(a, b, c, d) = (d, (sum << shift) | (sum >> (32 - shift)), b, c)
			}
		}
		state[0] &+= a
		state[1] &+= b
		state[2] &+= c
		state[3] &+= d
	}
}

/// AES-128 in a mode of CommonCrypto without padding, fed in pieces.
private final class AESCryptor {
	enum Mode {
		case cbc
		case ctr
	}

	private var cryptor: CCCryptorRef?

	init(_ mode: Mode, key: Data, initializationVector: Data) {
		precondition(key.count == kCCKeySizeAES128 && initializationVector.count == SMBCrypto.blockSize)
		let (ccMode, options) = switch mode {
		case .cbc: (CCMode(kCCModeCBC), CCModeOptions(0))
		case .ctr: (CCMode(kCCModeCTR), CCModeOptions(kCCModeOptionCTR_BE))
		}
		let status = key.withUnsafeBytes { key in
			initializationVector.withUnsafeBytes { initializationVector in
				CCCryptorCreateWithMode(CCOperation(kCCEncrypt), ccMode, CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), initializationVector.baseAddress, key.baseAddress, key.count, nil, 0, 0, options, &cryptor)
			}
		}
		precondition(status == kCCSuccess, "Creating the AES cryptor failed with status \(status)")
	}

	deinit {
		CCCryptorRelease(cryptor)
	}

	/// The input of the CBC mode must consist of whole blocks. The output may be the input's memory.
	func update(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) {
		guard !input.isEmpty else {
			return
		}
		var movedLength = 0
		let status = CCCryptorUpdate(cryptor, input.baseAddress, input.count, output.baseAddress, output.count, &movedLength)
		precondition(status == kCCSuccess && movedLength == input.count, "AES failed with status \(status)")
	}
}

/// The CBC-MAC that AES-CMAC and AES-CCM build on, fed in pieces of any length. It keeps back the last block, because AES-CMAC changes it.
private struct CBCMAC {
	private static let chunkLength = 4096

	private let cryptor: AESCryptor
	private var output = [UInt8](repeating: 0, count: CBCMAC.chunkLength)
	private(set) var lastBlock = Data()

	init(key: Data) {
		self.cryptor = AESCryptor(.cbc, key: key, initializationVector: Data(count: SMBCrypto.blockSize))
	}

	mutating func update(_ data: Data) {
		var data = data
		if !lastBlock.isEmpty {
			let missing = min(SMBCrypto.blockSize - lastBlock.count, data.count)
			lastBlock.append(data.prefix(missing))
			data = data.dropFirst(missing)
		}
		guard !data.isEmpty else {
			return
		}
		if !lastBlock.isEmpty {
			_ = encrypt(lastBlock)
		}
		let wholeLength = (data.count - 1) / SMBCrypto.blockSize * SMBCrypto.blockSize
		_ = encrypt(data.prefix(wholeLength))
		lastBlock = Data(data.dropFirst(wholeLength))
	}

	/// Pads the data with zeros up to the end of the block.
	mutating func pad() {
		lastBlock.append(Data(count: SMBCrypto.blockSize - lastBlock.count))
	}

	/// Encrypts the given last block, which replaces the one that was kept back.
	mutating func finalize(with block: Data) -> Data {
		return encrypt(block)
	}

	private mutating func encrypt(_ data: Data) -> Data {
		let cryptor = cryptor
		data.withUnsafeBytes { bytes in
			for offset in stride(from: 0, to: bytes.count, by: CBCMAC.chunkLength) {
				let chunk = UnsafeRawBufferPointer(rebasing: bytes[offset ..< min(offset + CBCMAC.chunkLength, bytes.count)])
				output.withUnsafeMutableBytes { cryptor.update(chunk, into: $0) }
			}
		}
		guard !data.isEmpty else {
			return Data()
		}
		let lastChunkLength = (data.count - 1) % CBCMAC.chunkLength + 1
		return Data(output[lastChunkLength - SMBCrypto.blockSize ..< lastChunkLength])
	}
}

/// AES-CMAC of RFC 4493.
struct AESCMAC {
	private let subkey: Data
	private let subkeyForPadding: Data
	private var mac: CBCMAC

	init(key: Data) {
		var cbc = CBCMAC(key: key)
		self.subkey = AESCMAC.double(cbc.finalize(with: Data(count: SMBCrypto.blockSize)))
		self.subkeyForPadding = AESCMAC.double(subkey)
		self.mac = CBCMAC(key: key)
	}

	mutating func update(_ data: Data) {
		mac.update(data)
	}

	mutating func finalize() -> Data {
		let isPadded = mac.lastBlock.count < SMBCrypto.blockSize
		var block = mac.lastBlock
		if isPadded {
			block.append(0x80)
			block.append(Data(count: SMBCrypto.blockSize - block.count))
		}
		return mac.finalize(with: Data(zip(block, isPadded ? subkeyForPadding : subkey).map { $0 ^ $1 }))
	}

	/// Multiplies by x in GF(2^128).
	private static func double(_ block: Data) -> Data {
		var doubled = Data(count: block.count)
		var carry: UInt8 = 0
		for (index, byte) in block.enumerated().reversed() {
			doubled[index] = byte << 1 | carry
			carry = byte >> 7
		}
		doubled[block.count - 1] ^= carry * 0x87
		return doubled
	}
}

/// AES-CCM of NIST SP 800-38C with at least one byte of associated data.
enum AESCCM {
	/// Encrypts the data in place and returns the tag.
	static func seal(_ data: inout Data, key: Data, nonce: Data, authenticating associatedData: Data, tagLength: Int = 16) -> Data {
		let tag = tag(of: data, length: tagLength, key: key, nonce: nonce, authenticating: associatedData)
		return applyKeyStream(to: &data, tag: tag, key: key, nonce: nonce)
	}

	/// Decrypts the data in place. Returns whether the tag is right, without which the data must not be used.
	static func open(_ data: inout Data, tag: Data, key: Data, nonce: Data, authenticating associatedData: Data) -> Bool {
		let receivedTag = applyKeyStream(to: &data, tag: tag, key: key, nonce: nonce)
		return SMBCrypto.isEqualInConstantTime(receivedTag, self.tag(of: data, length: tag.count, key: key, nonce: nonce, authenticating: associatedData))
	}

	private static func tag(of data: Data, length tagLength: Int, key: Data, nonce: Data, authenticating associatedData: Data) -> Data {
		precondition((7 ... 13).contains(nonce.count) && (1 ..< 0xFF00).contains(associatedData.count))
		let lengthFieldLength = 15 - nonce.count
		// Swift 6.2.0 can't type-check this inside the array literal in reasonable time.
		let flags = 0x40 + (tagLength - 2) / 2 * 8 + lengthFieldLength - 1
		var firstBlock = Data([UInt8(flags)])
		firstBlock.append(nonce)
		firstBlock.append(contentsOf: (0 ..< lengthFieldLength).reversed().map { UInt8(truncatingIfNeeded: $0 < 8 ? data.count >> ($0 * 8) : 0) })
		var mac = CBCMAC(key: key)
		mac.update(firstBlock)
		mac.update(Data([UInt8(associatedData.count >> 8), UInt8(associatedData.count & 0xFF)]))
		mac.update(associatedData)
		mac.pad()
		if !data.isEmpty {
			mac.update(data)
			mac.pad()
		}
		return mac.finalize(with: mac.lastBlock).prefix(tagLength)
	}

	/// Applies the key stream to the data and returns the tag after applying the first block of the key stream to it.
	private static func applyKeyStream(to data: inout Data, tag: Data, key: Data, nonce: Data) -> Data {
		var counterBlock = Data([UInt8(14 - nonce.count)])
		counterBlock.append(nonce)
		counterBlock.append(Data(count: SMBCrypto.blockSize - counterBlock.count))
		let cryptor = AESCryptor(.ctr, key: key, initializationVector: counterBlock)
		// The data starts with the second block of the key stream, also if the tag is shorter than the first one.
		var tagBlock = tag + Data(count: SMBCrypto.blockSize - tag.count)
		tagBlock.withUnsafeMutableBytes { cryptor.update(UnsafeRawBufferPointer($0), into: $0) }
		data.withUnsafeMutableBytes { cryptor.update(UnsafeRawBufferPointer($0), into: $0) }
		return tagBlock.prefix(tag.count)
	}
}
