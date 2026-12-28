import Foundation
@testable import SendspinKit
import Testing

struct JSONWireBoundaryTests {
    @Test
    func canonicallyEquivalentDistinctKeysAreAccepted() {
        let data = Data(#"{"type":"unknown","payload":{"é":1,"e\u0301":2}}"#.utf8)
        #expect(SendspinEncoding.messageType(of: data) == "unknown")
    }

    @Test(arguments: [
        #"{"é":1,"\u00e9":2}"#,
        #"{"😀":1,"\ud83d\ude00":2}"#
    ])
    func decodedScalarDuplicateKeysAreRejected(_ payload: String) {
        let data = Data("{\"type\":\"unknown\",\"payload\":\(payload)}".utf8)
        #expect(SendspinEncoding.messageType(of: data) == nil)
    }

    @Test(arguments: [
        #"{"key":"\q"}"#,
        #"{"key":"\u12xz"}"#,
        #"{"key":"\ud800"}"#,
        #"{"key":"\udc00"}"#,
        #"{"key":true,}"#,
        #"{"key":[true}}"#,
        #"{"key":tru}"#,
        #"{"key":01}"#,
        #"{"key":1.}"#,
        #"{"key":NaN}"#,
        #"{"key":true} false"#,
        "{\"key\":\"raw\u{0001}control\"}"
    ])
    func malformedSyntaxIsRejectedAtFullBoundary(_ payload: String) {
        let data = Data("{\"type\":\"unknown\",\"payload\":\(payload)}".utf8)
        #expect(SendspinEncoding.messageType(of: data) == nil)
    }

    @Test
    func invalidUTF8AndTrailingRootAreRejected() {
        var invalid = Data(#"{"type":"unknown","payload":{"key":""#.utf8)
        invalid.append(0xFF)
        invalid.append(Data(#""}}"#.utf8))
        #expect(SendspinEncoding.messageType(of: invalid) == nil)
        let trailing = Data(#"{"type":"unknown","payload":{}} {}"#.utf8)
        #expect(SendspinEncoding.messageType(of: trailing) == nil)
    }

    @Test
    func escapedPunctuationDoesNotChangeContainerParsing() {
        let data = Data(#"{"type":"unknown","payload":{"quote\"slash\/backslash\\braces{}[]":"\"\\/{}[]"}}"#.utf8)
        #expect(SendspinEncoding.messageType(of: data) == "unknown")
    }
}
