// SyntaxV2Tests.swift - The newer coordinate syntax.
//
// `@x` is shorthand for `me.x`, and `expr[@x = e1, @y = e2]` is a pull with
// simultaneous substitution. Both lower to exactly the IR the older spellings
// produce, so each test compiles the new form and the old form and requires
// identical JSON.

import XCTest
@testable import WEFTLib

final class SyntaxV2Tests: XCTestCase {

    /// Compile source and return a key-sorted JSON form, so two programs can be
    /// compared for IR equality. The "order" key is dropped: the order of strands
    /// within a bundle comes from set iteration and is not meaningful.
    private func normalizedIR(_ source: String) throws -> String {
        let json = try WeftCompiler().compileToJSON(source)
        guard var object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            XCTFail("compileToJSON did not produce an object")
            return ""
        }
        object.removeValue(forKey: "order")
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Tokenizer

    func testTokenizeAtSigil() throws {
        let tokens = try WeftTokenizer(source: "@x").tokenize()
        XCTAssertEqual(tokens[0].token, .at)
        XCTAssertEqual(tokens[1].token, .identifier("x"))
    }

    // MARK: - @name shorthand

    func testAtCoordinatesMatchMeCoordinates() throws {
        let newForm = "display[r, g, b] = [@x, @y, @t]"
        let oldForm = "display[r, g, b] = [me.x, me.y, me.t]"
        XCTAssertEqual(try normalizedIR(newForm), try normalizedIR(oldForm))
    }

    // MARK: - Pull

    func testSinglePullMatchesRemap() throws {
        let prelude = "img[r, g, b] = [me.x, me.y, me.t]\n"
        let pull = prelude + "display[r, g, b] = img[@x = @x - 0.1]"
        let remap = prelude + "display[r, g, b] = img(me.x ~ me.x - 0.1)"
        XCTAssertEqual(try normalizedIR(pull), try normalizedIR(remap))
    }

    func testSimultaneousPullMatchesTransposeRemap() throws {
        // Both substitutions read the original coordinates, so this is a transpose.
        let prelude = "img[r, g, b] = [me.x, me.y, me.t]\n"
        let pull = prelude + "display[r, g, b] = img[@x = @y, @y = @x]"
        let remap = prelude + "display[r, g, b] = img(me.x ~ me.y, me.y ~ me.x)"
        XCTAssertEqual(try normalizedIR(pull), try normalizedIR(remap))
    }

    func testTransposeIsNotTheIdentity() throws {
        // Guards against the equivalence tests passing on two no-op programs.
        let prelude = "img[r, g, b] = [me.x, me.y, me.t]\n"
        let identity = prelude + "display[r, g, b] = img"
        let transpose = prelude + "display[r, g, b] = img[@x = @y, @y = @x]"
        XCTAssertNotEqual(try normalizedIR(identity), try normalizedIR(transpose))
    }

    func testPullAcceptsCoordinateExpressionsOnTheRight() throws {
        let prelude = "img[r, g, b] = [me.x, me.y, me.t]\n"
        let pull = prelude + "display[r, g, b] = img[@x = @x + sin(@t) * 0.05, @y = @y]"
        let remap = prelude + "display[r, g, b] = img(me.x ~ me.x + sin(me.t) * 0.05, me.y ~ me.y)"
        XCTAssertEqual(try normalizedIR(pull), try normalizedIR(remap))
    }

    func testPullRequiresCoordinateName() {
        let source = "img[r, g, b] = [me.x, me.y, me.t]\ndisplay[r, g, b] = img[@ = 1]"
        XCTAssertThrowsError(try WeftCompiler().compile(source))
    }
}
