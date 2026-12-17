// AudioCodeGen.swift - Generate Swift audio render closures from IR

import Foundation

// MARK: - Audio Code Generator

public class AudioCodeGen {
    private let program: IRProgram
    private let swatch: Swatch

    /// Cache manager for accessing shared buffers
    private weak var cacheManager: CacheManager?

    /// Cache descriptors for audio domain
    private var cacheDescriptors: [CacheNodeDescriptor] = []

    /// Loaded audio samples by resource ID
    public var loadedSamples: [Int: AudioSampleBuffer] = [:]

    /// Tracks bundles currently being inlined to detect circular references
    private var inliningBundles: Set<String> = []

    /// Recursion depth counter to guard against stack overflow
    private var expressionDepth: Int = 0
    private static let maxExpressionDepth = 512

    public init(program: IRProgram, swatch: Swatch, cacheManager: CacheManager? = nil) {
        self.program = program
        self.swatch = swatch
        self.cacheManager = cacheManager
        // Filter to only audio domain caches
        self.cacheDescriptors = cacheManager?.getDescriptors(for: .audio) ?? []
    }

    /// Generate audio render function
    /// Returns a closure: (sampleIndex: Int, time: Double, sampleRate: Double) -> (left: Float, right: Float)
    public func generateRenderFunction() throws -> AudioRenderFunction {
        // Get output bundle name from AudioBackend bindings
        let outputBundleName = AudioBackend.bindings.compactMap { binding -> String? in
            if case .output(let output) = binding { return output.bundleName }
            return nil
        }.first

        guard let bundleName = outputBundleName,
              let playBundle = program.bundles[bundleName] else {
            // No play bundle -- return silent render function (scope-only programs)
            return { _, _, _ in (0.0, 0.0) }
        }

        // Build expression evaluators for each channel
        let channelEvaluators = try playBundle.strands.sorted(by: { $0.index < $1.index }).map { strand in
            try buildEvaluator(for: strand.expr)
        }
        let cacheTicks = try buildCacheTicks()

        // Return a render function that evaluates all channels
        return { (sampleIndex: Int, time: Double, sampleRate: Double) -> (Float, Float) in
            let context = AudioContext(
                sampleIndex: sampleIndex,
                time: time,
                sampleRate: sampleRate
            )

            for tick in cacheTicks {
                _ = tick(context)
            }

            // Evaluate channels
            let left = channelEvaluators.count > 0 ? channelEvaluators[0](context) : 0.0
            let right = channelEvaluators.count > 1 ? channelEvaluators[1](context) : left

            return (left, right)
        }
    }

    /// Generate scope render function if a "scope" bundle exists in the swatch.
    /// Returns (function, strandNames) or nil if no scope bundle.
    public func generateScopeFunction() throws -> (ScopeRenderFunction, [String])? {
        guard swatch.bundles.contains("scope"),
              let scopeBundle = program.bundles["scope"] else {
            return nil
        }

        let sortedStrands = scopeBundle.strands.sorted(by: { $0.index < $1.index })
        let strandNames = sortedStrands.map { $0.name }
        let evaluators = try sortedStrands.map { strand in
            try buildEvaluator(for: strand.expr)
        }

        let scopeFn: ScopeRenderFunction = { (sampleIndex: Int, time: Double, sampleRate: Double) -> [Float] in
            let context = AudioContext(
                sampleIndex: sampleIndex,
                time: time,
                sampleRate: sampleRate
            )
            return evaluators.map { $0(context) }
        }

        return (scopeFn, strandNames)
    }

    /// Generate scope functions for layout preview bundles.
    /// Returns [(bundleName, function, strandNames)] for each layout bundle in the audio swatch.
    public func generateLayoutScopeFunctions(bundles: [String]) throws -> [(String, ScopeRenderFunction, [String])] {
        var results: [(String, ScopeRenderFunction, [String])] = []

        for bundleName in bundles {
            guard swatch.bundles.contains(bundleName),
                  let bundle = program.bundles[bundleName] else { continue }

            let sortedStrands = bundle.strands.sorted(by: { $0.index < $1.index })
            let strandNames = sortedStrands.map { $0.name }
            let evaluators = try sortedStrands.map { strand in
                try buildEvaluator(for: strand.expr)
            }

            let fn: ScopeRenderFunction = { (sampleIndex: Int, time: Double, sampleRate: Double) -> [Float] in
                let context = AudioContext(
                    sampleIndex: sampleIndex,
                    time: time,
                    sampleRate: sampleRate
                )
                return evaluators.map { $0(context) }
            }

            results.append((bundleName, fn, strandNames))
        }

        return results
    }

    /// Generate evaluators for bundles that need cross-domain output.
    /// Returns [(bundleName, [(strandName, evaluator)])]
    public func generateOutputEvaluators(outputBundles: Set<String>) throws
        -> [(String, [(String, (AudioContext) -> Float)])]
    {
        var result: [(String, [(String, (AudioContext) -> Float)])] = []
        for bundleName in outputBundles.sorted() {
            guard let bundle = program.bundles[bundleName] else { continue }
            let strandEvals = try bundle.strands.sorted(by: { $0.index < $1.index }).map { strand in
                (strand.name, try buildEvaluator(for: strand.expr))
            }
            result.append((bundleName, strandEvals))
        }
        return result
    }

    /// Build an evaluator closure for an expression
    private func buildEvaluator(for expr: IRExpr) throws -> (AudioContext) -> Float {
        expressionDepth += 1
        defer { expressionDepth -= 1 }

        guard expressionDepth <= Self.maxExpressionDepth else {
            throw BackendError.unsupportedExpression(
                "Expression nested too deeply (\(expressionDepth) levels) — possible circular bundle reference")
        }

        switch expr {
        case .num(let value):
            let v = Float(value)
            return { _ in v }

        case .param(let name):
            // Return coordinate parameter
            return { context in
                switch name {
                case "i": return Float(context.sampleIndex)
                case "t": return Float(context.time)
                case "sampleRate": return Float(context.sampleRate)
                default: return 0.0
                }
            }

        case .index(let bundle, let indexExpr):
            if bundle == "me" {
                // Access coordinate
                if case .param(let field) = indexExpr {
                    return { context in
                        switch field {
                        case "i": return Float(context.sampleIndex)
                        case "t": return Float(context.time)
                        case "sampleRate": return Float(context.sampleRate)
                        default: return 0.0
                        }
                    }
                }
            }

            // Check if this index refers to a cache location - if so, return cache read to break cycle
            let cacheKey: String
            if case .param(let field) = indexExpr {
                cacheKey = "\(bundle).\(field)"
            } else if case .num(let idx) = indexExpr {
                cacheKey = "\(bundle).\(Int(idx))"
            } else {
                cacheKey = ""
            }

            // Look for matching cache descriptor
            if !cacheKey.isEmpty {
                for descriptor in cacheDescriptors {
                    let descKey1 = "\(descriptor.bundleName).\(descriptor.strandIndex)"
                    // Also check by strand name
                    if let targetBundle = program.bundles[descriptor.bundleName],
                       let strand = targetBundle.strands.first(where: { $0.index == descriptor.strandIndex }) {
                        let descKey2 = "\(descriptor.bundleName).\(strand.name)"
                        if cacheKey == descKey1 || cacheKey == descKey2 {
                            // This is a reference to a cache location - return cache read
                            let manager = self.cacheManager
                            return { _ in manager?.readAudioCache(descriptor: descriptor) ?? 0.0 }
                        }
                    }
                }
            }

            // Access another bundle
            if let targetBundle = program.bundles[bundle] {
                // Detect circular bundle references before inlining
                guard !inliningBundles.contains(bundle) else {
                    throw BackendError.unsupportedExpression(
                        "Circular reference: bundle '\(bundle)' is already being inlined")
                }
                inliningBundles.insert(bundle)
                defer { inliningBundles.remove(bundle) }

                if case .num(let idx) = indexExpr {
                    let strandIdx = Int(idx)
                    if strandIdx < targetBundle.strands.count {
                        return try buildEvaluator(for: targetBundle.strands[strandIdx].expr)
                    }
                } else if case .param(let field) = indexExpr {
                    if let strand = targetBundle.strands.first(where: { $0.name == field }) {
                        return try buildEvaluator(for: strand.expr)
                    }
                }
            }

            throw BackendError.unsupportedExpression("Cannot resolve bundle \(bundle)")

        case .binaryOp(let op, let left, let right):
            let leftEval = try buildEvaluator(for: left)
            let rightEval = try buildEvaluator(for: right)
            return try buildBinaryOp(op: op, left: leftEval, right: rightEval)

        case .unaryOp(let op, let operand):
            let operandEval = try buildEvaluator(for: operand)
            return try buildUnaryOp(op: op, operand: operandEval)

        case .builtin(let name, let args):
            return try buildBuiltin(name: name, args: args)

        case .call(let spindle, let args):
            // Inline spindle call
            guard let spindleDef = program.spindles[spindle] else {
                throw BackendError.unsupportedExpression("Unknown spindle: \(spindle)")
            }
            guard !spindleDef.returns.isEmpty else {
                throw BackendError.unsupportedExpression("Spindle \(spindle) has no returns")
            }
            // Build substitutions (params + locals) and inline the return expression
            let substitutions = IRTransformations.buildSpindleSubstitutions(spindleDef: spindleDef, args: args)
            var inlined = IRTransformations.substituteParams(in: spindleDef.returns[0], substitutions: substitutions)
            inlined = IRTransformations.substituteIndexRefs(in: inlined, substitutions: substitutions)
            return try buildEvaluator(for: inlined)

        case .extract(let callExpr, let index):
            // Extract specific return value from spindle call
            guard case .call(let spindle, let args) = callExpr else {
                throw BackendError.unsupportedExpression("Extract requires a call expression")
            }
            guard let spindleDef = program.spindles[spindle] else {
                throw BackendError.unsupportedExpression("Unknown spindle: \(spindle)")
            }
            guard index < spindleDef.returns.count else {
                throw BackendError.unsupportedExpression("Extract index \(index) out of bounds")
            }
            // Build substitutions (params + locals) and inline the return expression
            let substitutions = IRTransformations.buildSpindleSubstitutions(spindleDef: spindleDef, args: args)
            var inlined = IRTransformations.substituteParams(in: spindleDef.returns[index], substitutions: substitutions)
            inlined = IRTransformations.substituteIndexRefs(in: inlined, substitutions: substitutions)
            return try buildEvaluator(for: inlined)

        case .remap(let base, let substitutions):
            // Re-evaluate the base, through the dependencies this swatch computes,
            // at the remapped coordinates.
            let expanded = IRTransformations.expandForRemap(base, program: program) {
                swatch.bundles.contains($0)
            }
            let remapped = IRTransformations.applyRemap(to: expanded, substitutions: substitutions)
            return try buildEvaluator(for: remapped)

        case .cacheRead(let cacheId, _):
            // A back-reference to a cache (placed by cycle breaking): the cache's output
            // for this tick. The tap is the descriptor's own, so the node's is not needed.
            guard let descriptor = cacheDescriptors.first(where: { $0.id == cacheId }) else {
                return { _ in 0.0 }
            }
            let manager = self.cacheManager
            return { _ in manager?.readAudioCache(descriptor: descriptor) ?? 0.0 }
        }
    }

    // Audio input provider (set by backend via setInputProviders)
    public weak var audioInput: AudioInputProvider?

    /// Build binary operation evaluator
    private func buildBinaryOp(
        op: String,
        left: @escaping (AudioContext) -> Float,
        right: @escaping (AudioContext) -> Float
    ) throws -> (AudioContext) -> Float {
        switch op {
        case "+": return { ctx in left(ctx) + right(ctx) }
        case "-": return { ctx in left(ctx) - right(ctx) }
        case "*": return { ctx in left(ctx) * right(ctx) }
        case "/": return { ctx in left(ctx) / right(ctx) }
        case "%": return { ctx in fmodf(left(ctx), right(ctx)) }
        case "^": return { ctx in powf(left(ctx), right(ctx)) }
        case "<": return { ctx in left(ctx) < right(ctx) ? 1.0 : 0.0 }
        case ">": return { ctx in left(ctx) > right(ctx) ? 1.0 : 0.0 }
        case "<=": return { ctx in left(ctx) <= right(ctx) ? 1.0 : 0.0 }
        case ">=": return { ctx in left(ctx) >= right(ctx) ? 1.0 : 0.0 }
        case "==": return { ctx in left(ctx) == right(ctx) ? 1.0 : 0.0 }
        case "!=": return { ctx in left(ctx) != right(ctx) ? 1.0 : 0.0 }
        case "&&": return { ctx in (left(ctx) != 0 && right(ctx) != 0) ? 1.0 : 0.0 }
        case "||": return { ctx in (left(ctx) != 0 || right(ctx) != 0) ? 1.0 : 0.0 }
        default:
            throw BackendError.unsupportedExpression("Unknown binary operator: \(op)")
        }
    }

    /// Build unary operation evaluator
    private func buildUnaryOp(
        op: String,
        operand: @escaping (AudioContext) -> Float
    ) throws -> (AudioContext) -> Float {
        switch op {
        case "-": return { ctx in -operand(ctx) }
        case "!": return { ctx in operand(ctx) == 0 ? 1.0 : 0.0 }
        default:
            throw BackendError.unsupportedExpression("Unknown unary operator: \(op)")
        }
    }

    /// Build builtin function evaluator
    private func buildBuiltin(
        name: String,
        args: [IRExpr]
    ) throws -> (AudioContext) -> Float {
        // Handle cache specially - need to build closure that accesses shared buffer
        if name == "cache" {
            return try buildCacheAccess(args: args)
        }

        // Handle select specially - short-circuit evaluation
        if name == "select" {
            let argEvals = try args.map { try buildEvaluator(for: $0) }
            guard argEvals.count >= 2 else {
                return { _ in 0.0 }
            }
            let indexEval = argEvals[0]
            let branches = Array(argEvals.dropFirst())
            return { ctx in
                let idx = Int(indexEval(ctx))
                let clampedIdx = max(0, min(idx, branches.count - 1))
                return branches[clampedIdx](ctx)
            }
        }

        let argEvals = try args.map { try buildEvaluator(for: $0) }

        switch name {
        // Math functions
        case "sin": return { ctx in sinf(argEvals[0](ctx)) }
        case "cos": return { ctx in cosf(argEvals[0](ctx)) }
        case "tan": return { ctx in tanf(argEvals[0](ctx)) }
        case "asin": return { ctx in asinf(argEvals[0](ctx)) }
        case "acos": return { ctx in acosf(argEvals[0](ctx)) }
        case "atan": return { ctx in atanf(argEvals[0](ctx)) }
        case "atan2": return { ctx in atan2f(argEvals[0](ctx), argEvals[1](ctx)) }
        case "abs": return { ctx in abs(argEvals[0](ctx)) }
        case "floor": return { ctx in floorf(argEvals[0](ctx)) }
        case "ceil": return { ctx in ceilf(argEvals[0](ctx)) }
        case "round": return { ctx in roundf(argEvals[0](ctx)) }
        case "sqrt": return { ctx in sqrtf(argEvals[0](ctx)) }
        case "pow": return { ctx in powf(argEvals[0](ctx), argEvals[1](ctx)) }
        case "exp": return { ctx in expf(argEvals[0](ctx)) }
        case "log": return { ctx in logf(argEvals[0](ctx)) }
        case "log2": return { ctx in log2f(argEvals[0](ctx)) }

        // Utility functions
        case "min": return { ctx in min(argEvals[0](ctx), argEvals[1](ctx)) }
        case "max": return { ctx in max(argEvals[0](ctx), argEvals[1](ctx)) }
        case "clamp": return { ctx in min(max(argEvals[0](ctx), argEvals[1](ctx)), argEvals[2](ctx)) }
        case "lerp", "mix":
            return { ctx in
                let a = argEvals[0](ctx)
                let b = argEvals[1](ctx)
                let t = argEvals[2](ctx)
                return a + (b - a) * t
            }
        case "step":
            return { ctx in argEvals[1](ctx) < argEvals[0](ctx) ? 0.0 : 1.0 }
        case "smoothstep":
            return { ctx in
                let edge0 = argEvals[0](ctx)
                let edge1 = argEvals[1](ctx)
                let x = argEvals[2](ctx)
                let t = min(max((x - edge0) / (edge1 - edge0), 0.0), 1.0)
                return t * t * (3.0 - 2.0 * t)
            }
        case "fract":
            return { ctx in
                let v = argEvals[0](ctx)
                return v - floorf(v)
            }
        case "mod":
            return { ctx in fmodf(argEvals[0](ctx), argEvals[1](ctx)) }
        case "sign":
            return { ctx in
                let v = argEvals[0](ctx)
                if v > 0 { return 1.0 }
                if v < 0 { return -1.0 }
                return 0.0
            }

        // Noise (hash-based pseudo-random - same formula as Metal)
        case "noise":
            let xEval = argEvals[0]
            let yEval = argEvals.count > 1 ? argEvals[1] : { _ in Float(0.0) }
            return { ctx in
                let x = xEval(ctx)
                let y = yEval(ctx)
                // dot(float2(x, y), float2(12.9898, 78.233))
                let dot = x * 12.9898 + y * 78.233
                // fract(sin(dot) * 43758.5453)
                let sinVal = sinf(dot)
                let scaled = sinVal * 43758.5453
                return scaled - floorf(scaled)
            }

        // Hardware inputs - now handled as builtins
        case "microphone":
            // microphone(offset, channel)
            guard args.count >= 2 else {
                return { _ in 0.0 }
            }
            let offsetEval = argEvals[0]
            // Extract channel as static value from raw args
            let channel: Int
            if case .num(let ch) = args[1] {
                channel = Int(ch)
            } else {
                channel = 0
            }
            // Capture audioInput directly (not through self, since AudioCodeGen is temporary)
            let audioInput = self.audioInput
            return { ctx in
                guard let audioInput = audioInput else { return 0.0 }
                let sampleOffset = Int(offsetEval(ctx))
                return audioInput.getSample(at: ctx.sampleIndex + sampleOffset, channel: channel)
            }

        case "camera", "texture":
            // Camera and texture not applicable to audio - return 0
            return { _ in 0.0 }

        case "sample":
            // sample(resourceId, offset, channel)
            guard args.count >= 3 else {
                return { _ in 0.0 }
            }

            // Get resource ID from first arg (must be static)
            let resourceId: Int
            if case .num(let rid) = args[0] {
                resourceId = Int(rid)
            } else {
                return { _ in 0.0 }
            }

            // Get channel from third arg (must be static)
            let channel: Int
            if case .num(let ch) = args[2] {
                channel = Int(ch)
            } else {
                channel = 0
            }

            let offsetEval = argEvals[1]
            let samples = self.loadedSamples

            return { ctx in
                guard let buffer = samples[resourceId] else { return 0.0 }
                let offset = Int(offsetEval(ctx))
                return buffer.getSample(at: offset, channel: channel)
            }

        // Universal input builtins
        case "mouse":
            // mouse(channel) - returns x, y, or down based on channel
            // channel 0 = x, channel 1 = y, channel 2 = down
            guard args.count >= 1 else {
                return { _ in 0.0 }
            }
            let channel: Int
            if case .num(let ch) = args[0] {
                channel = Int(ch)
            } else {
                // Dynamic channel - evaluate at runtime
                let channelEval = argEvals[0]
                return { ctx in
                    let ch = Int(channelEval(ctx))
                    let state = InputState.shared.getMouseState()
                    switch ch {
                    case 0: return state.x
                    case 1: return state.y
                    case 2: return state.down
                    default: return state.x
                    }
                }
            }
            // Static channel
            return { _ in
                let state = InputState.shared.getMouseState()
                switch channel {
                case 0: return state.x
                case 1: return state.y
                case 2: return state.down
                default: return state.x
                }
            }

        case "key":
            // key(keyCode) - returns 0.0 or 1.0 based on key state
            guard args.count >= 1 else {
                return { _ in 0.0 }
            }
            if case .num(let code) = args[0] {
                // Static key code - most common case
                let keyCode = Int(code)
                return { _ in
                    InputState.shared.getKeyState(keyCode: keyCode)
                }
            }
            // Dynamic key code - evaluate at runtime
            let keyCodeEval = argEvals[0]
            return { ctx in
                let keyCode = Int(keyCodeEval(ctx))
                return InputState.shared.getKeyState(keyCode: keyCode)
            }

        default:
            throw BackendError.unsupportedExpression("Unknown builtin: \(name)")
        }
    }

    /// Build cache access closure that uses shared buffer via CacheManager
    /// An expression with every bundle reference in one form, `.index(bundle, .num(i))`,
    /// for matching a cache node to its descriptor. Cycle breaking rewrites a cache's
    /// self-references to cacheRead nodes in the program but not in the descriptor,
    /// and a strand may be referenced by name or by index.
    private func normalizedReferences(_ expr: IRExpr) -> IRExpr {
        switch expr {
        case .cacheRead(let cacheId, _):
            guard let descriptor = cacheDescriptors.first(where: { $0.id == cacheId }) else { return expr }
            return .index(bundle: descriptor.bundleName, indexExpr: .num(Double(descriptor.strandIndex)))
        case .index(let bundle, .param(let field)) where bundle != "me":
            guard let strand = program.bundles[bundle]?.strands.first(where: { $0.name == field }) else { return expr }
            return .index(bundle: bundle, indexExpr: .num(Double(strand.index)))
        default:
            return expr.mapChildren(normalizedReferences)
        }
    }

    /// One evaluator per audio cache in this swatch, each of which ticks its cache.
    ///
    /// Run at the start of every sample. A cache an output reaches only by reference
    /// (`trail` read by `play`, or the bundle `back` creates) is otherwise read but
    /// never written. Ticking twice in one sample is harmless: a cache writes only
    /// when its signal changes.
    private func buildCacheTicks() throws -> [(AudioContext) -> Float] {
        try cacheDescriptors.compactMap { descriptor in
            guard swatch.bundles.contains(descriptor.bundleName),
                  let strand = program.bundles[descriptor.bundleName]?.strands
                      .first(where: { $0.index == descriptor.strandIndex }) else {
                return nil
            }
            return try buildEvaluator(for: strand.expr)
        }
    }

    private func buildCacheAccess(args: [IRExpr]) throws -> (AudioContext) -> Float {
        // cache(value, history_size, tap_index, signal)
        guard args.count >= 4 else {
            throw BackendError.unsupportedExpression("cache requires 4 arguments")
        }

        // Find matching descriptor by comparing value and signal expressions
        // This is more robust than relying on traversal order
        let value = normalizedReferences(args[0])
        guard let descriptor = cacheDescriptors.first(where: { desc in
            desc.signalExpr == args[3] && normalizedReferences(desc.valueExpr) == value
        }) else {
            // Fallback: no descriptor available, just return value
            let valueEval = try buildEvaluator(for: args[0])
            return valueEval
        }

        // Build evaluators for value and signal expressions
        let valueEval = try buildEvaluator(for: args[0])
        let signalEval = try buildEvaluator(for: args[3])

        // Capture cache manager and descriptor for closure
        let manager = self.cacheManager

        return { ctx in
            let signal = signalEval(ctx)
            guard let mgr = manager else { return valueEval(ctx) }
            return mgr.tickAudioCache(descriptor: descriptor, signal: signal) { valueEval(ctx) }
        }
    }
}

// MARK: - Audio Context

public struct AudioContext {
    public let sampleIndex: Int
    public let time: Double
    public let sampleRate: Double

    public init(sampleIndex: Int, time: Double, sampleRate: Double) {
        self.sampleIndex = sampleIndex
        self.time = time
        self.sampleRate = sampleRate
    }
}

// MARK: - Audio Render Function Type

public typealias AudioRenderFunction = (Int, Double, Double) -> (Float, Float)
public typealias ScopeRenderFunction = (Int, Double, Double) -> [Float]

// MARK: - Audio Input Source Protocol (Deprecated)

/// Deprecated: Use AudioInputProvider instead
/// This typealias exists for backward compatibility
public typealias AudioInputSource = AudioInputProvider
