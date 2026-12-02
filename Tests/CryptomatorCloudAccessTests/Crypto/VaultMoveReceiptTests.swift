//
//  VaultMoveReceiptTests.swift
//  CryptomatorCloudAccessTests
//
//  Created by Tobias Hagemann on 01.12.26.
//  Copyright © 2026 Skymatic GmbH. All rights reserved.
//

import Foundation
import Testing
@testable import CryptomatorCloudAccessCore

extension UnitTests {
	struct VaultMoveReceiptTests {
		private static let digest = ["d", "AB", "CDEFGHIJKLMNOPQRSTUVWXYZ234567"]

		@Test
		func roundTripsThroughJSON() throws {
			let receipt = try VaultMoveReceipt(layout: .c9r, vaultBinding: "binding", sourceReference: Self.digest + ["a.c9r"], targetReference: Self.digest + ["b.c9s"], dirId: Data("dir-id".utf8), targetAncestors: [VaultMoveReceipt.AncestorLink(reference: Self.digest + ["p.c9r"], dirId: Data("parent-id".utf8))])
			let decoded = try JSONDecoder().decode(VaultMoveReceipt.self, from: JSONEncoder().encode(receipt))
			#expect(decoded == receipt)
		}

		/// A version-1 receipt as JSON, which pins the field names that apps persist.
		@Test
		func decodesPersistedVersionOneReceipt() throws {
			let json = #"{"version":1,"layout":"c9r","vaultBinding":"binding","sourceReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","a.c9r"],"targetReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","b.c9s"],"dirId":"ZGlyLWlk","targetAncestors":[{"reference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","p.c9r"],"dirId":"cGFyZW50LWlk"}]}"#
			let receipt = try VaultMoveReceipt(layout: .c9r, vaultBinding: "binding", sourceReference: Self.digest + ["a.c9r"], targetReference: Self.digest + ["b.c9s"], dirId: Data("dir-id".utf8), targetAncestors: [VaultMoveReceipt.AncestorLink(reference: Self.digest + ["p.c9r"], dirId: Data("parent-id".utf8))])
			#expect(try JSONDecoder().decode(VaultMoveReceipt.self, from: Data(json.utf8)) == receipt)
		}

		/// Each case changes one field of a valid receipt.
		@Test(arguments: [
			("version", #""version":2"#),
			("layout", #""layout":"vaultFormat9""#),
			("first segment", #""sourceReference":["e","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","a.c9r"]"#),
			("3 segments", #""sourceReference":["d","AB","a.c9r"]"#),
			("5 segments", #""sourceReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","a.c9r","b"]"#),
			("..", #""sourceReference":["d","AB","..","a.c9r"]"#),
			("slash", #""sourceReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","x\/a.c9r"]"#),
			("digest lengths", #""sourceReference":["d","x","y","a.c9r"]"#),
			("digest character", #""sourceReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234561","a.c9r"]"#),
			("empty dir ID", #""dirId":"""#),
			("oversized dir ID", "\"dirId\":\"\(Data(count: vaultDirFileMaxLength + 1).base64EncodedString())\""),
			("identical references", #""targetReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","a.c9r"]"#),
			("C9R name", #""targetReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","b"]"#),
			("ancestor naming the moved directory", #""targetAncestors":[{"reference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","p.c9r"],"dirId":"ZGlyLWlk"}]"#),
			("ancestor reference", #""targetAncestors":[{"reference":["d","AB","..","p.c9r"],"dirId":"cGFyZW50LWlk"}]"#),
			("empty ancestor dir ID", #""targetAncestors":[{"reference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","p.c9r"],"dirId":""}]"#)
		])
		func decodingInvalidReceiptThrows(name: String, field: String) throws {
			let fields = [
				#""version":1"#,
				#""layout":"c9r""#,
				#""vaultBinding":"binding""#,
				#""sourceReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","a.c9r"]"#,
				#""targetReference":["d","AB","CDEFGHIJKLMNOPQRSTUVWXYZ234567","b.c9s"]"#,
				#""dirId":"ZGlyLWlk""#,
				#""targetAncestors":[]"#
			]
			let key = try #require(field.split(separator: ":").first)
			let json = "{\(fields.map { $0.hasPrefix(key) ? field : $0 }.joined(separator: ","))}"
			#expect(throws: DecodingError.self, "\(name)") { try JSONDecoder().decode(VaultMoveReceipt.self, from: Data(json.utf8)) }
		}

		/// A VF6 reference is a dir file with a `0` prefix or a `.lng` name of 32 Base32 characters, never a file's name.
		@Test(arguments: [("0dir", true), ("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567.lng", true), ("file", false), ("ABC.lng", false), ("a.c9r", false)])
		func validatesVaultFormat6Names(name: String, isValid: Bool) {
			let receipt = try? VaultMoveReceipt(layout: .vaultFormat6, vaultBinding: "binding", sourceReference: Self.digest + [name], targetReference: Self.digest + ["0other"], dirId: Data("dir-id".utf8), targetAncestors: [])
			#expect((receipt != nil) == isValid)
		}
	}
}
