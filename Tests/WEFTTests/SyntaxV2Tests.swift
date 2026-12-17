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

    func testPullReachesCoordinatesInsideFunctions() throws {
        // f's body reads @i directly, not through a parameter.
        let source = """
        f(a) = a * @i
        play[0] = f(3)[@i = 7]
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 100), 21)
    }

    // MARK: - Definitions

    func testFunctionDefinition() throws {
        let source = """
        double(x) = x * 2
        play[0] = double(@i)
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 21), 42)
    }

    func testBareNameReadsOneStrandSignal() throws {
        let source = """
        cols = 50
        play[0] = cols + 1
        """
        XCTAssertEqual(try evaluatePlay(source), 51)
    }

    func testBareNameOfWideSignalIsRejected() {
        // img has three strands, so a bare `img` in arithmetic is ambiguous.
        let source = "img[r, g, b] = [1, 2, 3]\nplay[0] = img + 1"
        XCTAssertThrowsError(try WeftCompiler().compile(source))
    }

    // MARK: - where

    func testWhereSubstitutesBindings() throws {
        let source = "play[0] = a * b where { a = @i; b = 3 }"
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 5), 15)
    }

    func testWhereBindingsMayUseEachOtherInAnyOrder() throws {
        let source = """
        play[0] = a
          where {
            a = b + 1
            b = @i * 2
          }
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 5), 11)
    }

    func testWhereCoordinateBindingIsAPull() throws {
        // a is defined outside the block, so this also needs the pull to reach into a.
        let source = """
        a.v = @i * 2
        play[0] = a.v where { @i = @i + 5 }
        """
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 0), 10)
    }

    func testWhereInsideFunctionDefinition() throws {
        let source = """
        lerp2(lo, hi, k) = lo + (hi - lo) * s
          where { s = k * k }
        play[0] = lerp2(10, 20, 0.5)
        """
        XCTAssertEqual(try evaluatePlay(source), 12.5)
    }

    func testNestedWhere() throws {
        let source = "play[0] = a where { a = b * 2 where { b = @i + 1 } }"
        XCTAssertEqual(try evaluatePlay(source, sampleIndex: 4), 10)
    }

    func testWhereCycleIsRejected() {
        let source = "play[0] = a where { a = b; b = a }"
        XCTAssertThrowsError(try WeftCompiler().compile(source)) { error in
            XCTAssertTrue("\(error)".contains("a -> b -> a"), "unexpected error: \(error)")
        }
    }

    func testWhereNameBoundTwiceIsRejected() {
        XCTAssertThrowsError(try WeftCompiler().compile("play[0] = a where { a = 1; a = 2 }"))
    }

    // MARK: - back

    /// Load source into a Coordinator (which runs the cache pipeline) and evaluate
    /// `play` on consecutive samples, so stateful signals advance between them.
    private func playSequence(_ source: String, samples: Int) throws -> [Float] {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Cache buffers need a Metal device")
        }
        let coordinator = Coordinator()
        try coordinator.load(json: try WeftCompiler().compileToJSON(source))
        let program = try XCTUnwrap(coordinator.program)
        coordinator.cacheManager.allocateBuffers(device: device, width: 1, height: 1)

        let swatch = Swatch(backend: "audio", bundles: Set(program.bundles.keys), isSink: true)
        let render = try AudioCodeGen(
            program: program,
            swatch: swatch,
            cacheManager: coordinator.cacheManager
        ).generateRenderFunction()
        return (0..<samples).map { i in render(i, Double(i) / 44100, 44100).0 }
    }

    func testBackReadsThePreviousStep() throws {
        // One step is one sample here; the first sample has no past, so it reads 0.
        let values = try playSequence("play[0] = back(@i + 100)", samples: 4)
        XCTAssertEqual(values, [0, 100, 101, 102])
    }

    func testBackAllowsSelfReference() throws {
        // A counter: each step adds one to the previous step's value.
        let source = """
        count = back(count) + 1
        play[0] = count
        """
        XCTAssertEqual(try playSequence(source, samples: 5), [1, 2, 3, 4, 5])
    }

    func testBackFeedbackDecays() throws {
        // A one-sample pulse, then each step halves the previous: the trail pattern.
        let source = """
        pulse = 1 - min(@i, 1)
        level = max(pulse, back(level) * 0.5)
        play[0] = level
        """
        XCTAssertEqual(try playSequence(source, samples: 4), [1, 0.5, 0.25, 0.125])
    }

    func testBackInsideFunction() throws {
        // Inside a function, back stays an inline cache (see WeftDesugar).
        let source = """
        delayed(s) = back(s)
        play[0] = delayed(@i + 100)
        """
        XCTAssertEqual(try playSequence(source, samples: 4), [0, 100, 101, 102])
    }

    func testBackShaderCompilesOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let coordinator = Coordinator()
        try coordinator.load(json: try WeftCompiler().compileToJSON("""
        spot = 1 - step(0.05, abs(@x - 0.5) + abs(@y - 0.5))
        glow = max(spot, back(glow) * 0.9)
        display = [glow, @x, back(@y)]
        """))
        let program = try XCTUnwrap(coordinator.program)
        let swatch = Swatch(backend: "visual", bundles: Set(program.bundles.keys), isSink: true)
        let shader = try MetalCodeGen(
            program: program,
            swatch: swatch,
            cacheDescriptors: coordinator.cacheManager.getDescriptors(for: .visual)
        ).generate()
        XCTAssertNoThrow(try device.makeLibrary(source: shader, options: nil))
    }

    // MARK: - A whole program

    func testNewSyntaxProgramMatchesOldSyntax() throws {
        // The same jittered-grid lookup, written both ways. load() only runs on the GPU,
        // so both versions output the texture coordinates load would sample, and a pull
        // turns sample index and time into many (x, y, t) points to compare.
        let old = """
        size[rows, cols] = [50,50]
        uneven.v = 5
        speed.v  = 2

        spindle rnd(n, key) {
            return.0 = fract(sin(n * 12.9898 + key * 78.233) * 43758.5453)
        }

        spindle wander(n, key, t) {
            clock.v = t * (0.5 + rnd(n, key + 0.5)) + 10 * rnd(n, key + 0.25)
            vals[a, b, c] = [rnd(n, key + floor(clock.v)),
                             rnd(n, key + floor(clock.v) + 1),
                             fract(clock.v) * fract(clock.v) * (3 - 2 * fract(clock.v))]
            return.0 = vals.a + (vals.b - vals.a) * vals.c
        }

        spindle slot(p, count, key, amt, t) {
            i.v = floor(p)
            edge.v = amt * wander(i.v, key, t)
            return.0 = clamp(i.v + floor(fract(p) - edge.v), 0, count - 1)
        }

        col.v = slot(me.x * size.cols, size.cols, 0, uneven.v, speed.v * me.t)
        row.v = slot(me.y * size.rows, size.rows, 100, uneven.v, speed.v * me.t)

        look.u = (col.v + 0.5) / size.cols
        look.v = (row.v + 0.5) / size.rows

        play[0] = (look.u * 100 + look.v)[@x = fract(@i * 0.37), @y = fract(@i * 0.61)]
        """

        let new = """
        rows = 50
        cols = 50
        uneven = 5
        speed = 2

        rnd(n, key) = fract(sin(n * 12.9898 + key * 78.233) * 43758.5453)

        wander(n, key, t) = a + (b - a) * c
          where {
            clock = t * (0.5 + rnd(n, key + 0.5)) + 10 * rnd(n, key + 0.25)
            a = rnd(n, key + floor(clock))
            b = rnd(n, key + floor(clock) + 1)
            c = fract(clock) * fract(clock) * (3 - 2 * fract(clock))
          }

        slot(p, count, key, amt, t) = clamp(i + floor(fract(p) - edge), 0, count - 1)
          where {
            i = floor(p)
            edge = amt * wander(i, key, t)
          }

        col = slot(@x * cols, cols, 0, uneven, speed * @t)
        row = slot(@y * rows, rows, 100, uneven, speed * @t)

        play[0] = (u * 100 + v)[@x = fract(@i * 0.37), @y = fract(@i * 0.61)]
          where {
            u = (col + 0.5) / cols
            v = (row + 0.5) / rows
          }
        """

        let compile = { (source: String) throws -> AudioRenderFunction in
            let program = try WeftCompiler().compile(source)
            let swatch = Swatch(backend: "audio", bundles: Set(program.bundles.keys), isSink: true)
            return try AudioCodeGen(program: program, swatch: swatch).generateRenderFunction()
        }
        let renderOld = try compile(old)
        let renderNew = try compile(new)

        var distinct = Set<Float>()
        for i in 0..<400 {
            let t = Double(i) * 0.173
            let expected = renderOld(i, t, 44100).0
            XCTAssertEqual(renderNew(i, t, 44100).0, expected, accuracy: 1e-5, "sample \(i), t \(t)")
            distinct.insert(expected)
        }
        // Guards against both versions agreeing on something trivial.
        XCTAssertGreaterThan(distinct.count, 100)
    }
}
