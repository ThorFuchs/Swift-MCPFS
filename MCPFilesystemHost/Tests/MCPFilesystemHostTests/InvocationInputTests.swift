// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystemHost

@Test func inlineJSONRetainsOriginalBytesAndNeverReadsInput() throws {
    let raw = " \n{\"large\":9007199254740993,\"negative\":-0,\"decimal\":1.2300,\"exp\":2e+3,\"text\":\"\\u0061\"}\t"
    let input = try InvocationInput.parse(["--json", raw])
    let result = try input.arguments { _ in Issue.record("unexpected stdin read"); return nil }
    #expect(result == Data(raw.utf8))
}

@Test func namedArgumentsPreserveValuesAndEscapeOnlyNames() throws {
    let input = try InvocationInput.parse([
        "--arg", "large", "9007199254740993", "--arg", "decimal", "1.2300e+2",
        "--arg", "quoted\"key", #""literal\u0061""#,
        "--arg", "nested", #" { "a": [true, null, -0] } "#,
    ])
    let bytes = try input.arguments { _ in Issue.record("unexpected stdin read"); return nil }
    let expected = #"{"large":9007199254740993,"decimal":1.2300e+2,"quoted\"key":"literal\u0061","nested": { "a": [true, null, -0] } }"#
    #expect(bytes == Data(expected.utf8))
}

@Test func argumentNamesUseExactUTF8Identity() throws {
    let composed = "\u{e9}", decomposed = "e\u{301}"
    #expect(composed == decomposed)
    #expect(Data(composed.utf8) != Data(decomposed.utf8))
    let input = try InvocationInput.parse(["--arg", composed, "1", "--arg", decomposed, "2"])
    let result = try input.arguments { _ in nil }
    let expected = Data("{\"\(composed)\":1,\"\(decomposed)\":2}".utf8)
    #expect(result == expected)
    #expect(throws: InvocationInputError.duplicateName) {
        try InvocationInput.parse(["--arg", composed, "1", "--arg", composed, "2"])
    }
}

@Test(arguments: [
    [String](), ["{}"], ["--json"], ["--stdin", "--json", "{}"],
    ["--arg", "x"], ["--arg", "x", "1", "--stdin"], ["--other", "x", "1"],
])
func invocationInputFormsNeverMix(args: [String]) {
    #expect(throws: InvocationInputError.invalidSyntax) { try InvocationInput.parse(args) }
}

@Test(arguments: ["[]", "null", "true", "42", #""string""#, "{", "{}{}", "{\"x\":NaN}"])
func inlineInputMustBeOneJSONObject(raw: String) {
    #expect(throws: InvocationInputError.invalidJSON) { try InvocationInput.parse(["--json", raw]) }
}

@Test(arguments: ["", "NaN", "undefined", "1 2", "[", "truefalse"])
func namedValuesMustBeOneJSONValue(raw: String) {
    #expect(throws: InvocationInputError.invalidJSON) { try InvocationInput.parse(["--arg", "value", raw]) }
}

@Test func namedInputBudgetsIncludeKeyEscapesAndFraming() throws {
    #expect(throws: InvocationInputError.invalidName) { try InvocationInput.parse(["--arg", "", "0"]) }
    #expect(throws: InvocationInputError.invalidName) {
        try InvocationInput.parse(["--arg", String(repeating: "x", count: InvocationInput.maximumNameBytes + 1), "0"])
    }
    #expect(throws: InvocationInputError.invalidName) { try InvocationInput.parse(["--arg", "bad\u{0}name", "0"]) }
    let allowed = (0..<InvocationInput.maximumNamedArguments).flatMap { ["--arg", "k\($0)", "0"] }
    _ = try InvocationInput.parse(allowed)
    #expect(throws: InvocationInputError.invalidSyntax) { try InvocationInput.parse(allowed + ["--arg", "overflow", "0"]) }
    let value = "\"" + String(repeating: "x", count: InvocationInput.maximumBytes - 2) + "\""
    #expect(throws: InvocationInputError.inputLimit) { try InvocationInput.parse(["--arg", "key", value]) }
    #expect(throws: InvocationInputError.inputLimit) {
        try InvocationInput.parse(["--json", String(repeating: " ", count: InvocationInput.maximumBytes + 1)])
    }
}

@Test func stdinIsReadOnlyWhenRequestedAndPreservesSplitUTF8() throws {
    let input = try InvocationInput.parse(["--stdin"])
    #expect(input == .standardInput)
    let expected = Data("{\"text\":\"\u{1f98a}\",\"n\":9007199254740993}".utf8)
    var pending = Array(expected), requests = 0
    let result = try input.arguments { maximum in
        #expect(maximum > 0 && maximum <= 32_768)
        requests += 1
        guard !pending.isEmpty else { return nil }
        return Data([pending.removeFirst()])
    }
    #expect(result == expected)
    #expect(requests == expected.count + 1)
}

@Test func stdinCannotCrossBudgetOrAdmitInvalidUTF8() throws {
    let prefix = Data("{\"x\":\"".utf8), suffix = Data("\"}".utf8)
    let exact = prefix + Data(repeating: 120, count: InvocationInput.maximumBytes - prefix.count - suffix.count) + suffix
    var cursor = 0
    let accepted = try InvocationInput.standardInput.arguments { maximum in
        let next = Data(exact.dropFirst(cursor).prefix(maximum)); cursor += next.count
        return next
    }
    #expect(accepted == exact)
    var first = true
    #expect(throws: InvocationInputError.inputLimit) {
        try InvocationInput.standardInput.arguments { _ in
            if first { first = false; return Data(repeating: 32, count: InvocationInput.maximumBytes) }
            return Data([32])
        }
    }
    var invalid = true
    #expect(throws: InvocationInputError.invalidJSON) {
        try InvocationInput.standardInput.arguments { _ in
            if invalid { invalid = false; return Data([123, 34, 120, 34, 58, 34, 255, 34, 125]) }
            return nil
        }
    }
}

@Test func stdinReadErrorIsPreservedBeforeAnyInvocation() {
    enum Failure: Error, Equatable { case read }
    #expect(throws: Failure.read) {
        try InvocationInput.standardInput.arguments { _ in throw Failure.read }
    }
}
