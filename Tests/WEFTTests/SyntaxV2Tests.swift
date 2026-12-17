// SyntaxV2Tests.swift - The newer coordinate syntax.
//
// `@x` is shorthand for `me.x`, and `expr[@x = e1, @y = e2]` is a pull with
// simultaneous substitution. Both lower to exactly the IR the older spellings
// produce, so each test compiles the new form and the old form and requires
// identical JSON.

import Metal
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

    // MARK: - Domain analysis

    /// Compile and annotate source, returning the dimension names of one signal.
    private func domainNames(of signal: String, in source: String) throws -> Set<String> {
        let program = try WeftCompiler().compile(source)
        let annotated = AnnotationPass(
            program: program,
            coordinateSpecs: MetalBackend.coordinateSpecs,
            primitiveSpecs: MetalBackend.primitiveSpecs
        ).annotate()
        let annotation = try XCTUnwrap(annotated.signals[signal], "no annotation for \(signal)")
        return Set(annotation.domain.map(\.name))
    }

    func testTransposeDomainsFollowTheSubstitution() throws {
        // Substitution is simultaneous, so each strand's domain is its own
        // coordinates with the replaced ones swapped for their replacements.
        let source = """
        img[r, g, b] = [@x, @y, @t]
        display[r, g, b] = img[@x = @y, @y = @x - 0.1 * sin(@t)]
        """
        XCTAssertEqual(try domainNames(of: "display.r", in: source), ["y"])
        XCTAssertEqual(try domainNames(of: "display.g", in: source), ["x", "t"])
        XCTAssertEqual(try domainNames(of: "display.b", in: source), ["t"])
    }

    func testUnusedSubstitutionAddsNoDomain() throws {
        // img.r depends only on x, so substituting y contributes nothing.
        let source = """
        img[r, g, b] = [@x, @y, @t]
        display[r, g, b] = img[@y = @t]
        """
        XCTAssertEqual(try domainNames(of: "display.r", in: source), ["x"])
        XCTAssertEqual(try domainNames(of: "display.g", in: source), ["t"])
    }

    // MARK: - Evaluation

    /// Compile source and evaluate the `play` output on the audio backend, with every
    /// bundle in one swatch, at one sample.
    private func evaluatePlay(_ source: String, sampleIndex: Int = 0, time: Double = 0.5) throws -> Float {
        let program = try WeftCompiler().compile(source)
        let swatch = Swatch(backend: "audio", bundles: Set(program.bundles.keys), isSink: true)
        let render = try AudioCodeGen(program: program, swatch: swatch).generateRenderFunction()
        return render(sampleIndex, time, 44100).0
    }

    func testPullReevaluatesDependencies() throws {
        // b depends on @i only through a, so the pull must reach into a:
        // b at i = 0 + 10 is (0 + 10) * 2.
        let source = """
        a.v = @i
        b.v = a.v * 2
        play[0] = b.v[@i = @i + 10]
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 0), 20)
    }

    func testChainedPullsCompose() throws {
        // The outer pull feeds the inner one: a at i = (3 * 1) + 10.
        let source = """
        a.v = @i
        play[0] = a.v[@i = @i + 10][@i = @i * 3]
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 1), 13)
    }

    func testChainedPullsKeepOuterOnlyCoordinates() throws {
        // The inner pull sets i from t; the outer sets t, which c also reads directly.
        // So c = i + 100 * t with i = 2 and t = 2.
        let source = """
        c.v = @i + 100 * @t
        play[0] = c.v[@i = @t][@t = 2]
        """
        XCTAssertEqual(try evaluatePlay(source, time: 0.5), 202)
    }

    func testPullShaderCompilesOnMetal() throws {
        // The numbers are covered by the audio tests above, through the same IR
        // functions. This checks that the Metal side turns a transitive, chained pull
        // into a shader the Metal compiler accepts.
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let program = try WeftCompiler().compile("""
        a.v = @x
        b.v = a.v * 2
        display[r, g, b] = [b.v[@x = @y], b.v[@x = @y][@y = @t], 0]
        """)
        let swatch = Swatch(backend: "visual", bundles: Set(program.bundles.keys), isSink: true)
        let shader = try MetalCodeGen(program: program, swatch: swatch).generate()
        XCTAssertNoThrow(try device.makeLibrary(source: shader, options: nil))
    }

    func testDuplicateCoordinateInPullIsRejected() {
        let source = "a.v = @i\nplay[0] = a.v[@i = 1, @i = 2]"
        XCTAssertThrowsError(try WeftCompiler().compile(source))
    }

    func testPullRequiresCoordinateName() {
        let source = "img[r, g, b] = [me.x, me.y, me.t]\ndisplay[r, g, b] = img[@ = 1]"
        XCTAssertThrowsError(try WeftCompiler().compile(source))
    }
}
