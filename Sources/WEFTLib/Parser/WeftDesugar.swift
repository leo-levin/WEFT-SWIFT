// WeftDesugar.swift - AST-to-AST desugaring pass
//
// 1. back(s) is s one step earlier, where a step is one tick of t: a frame for
//    visuals, a sample for audio. It is a cache, cache(s, 2, 1, me.t), so a signal may
//    refer to itself through back: `trail = max(dot, back(trail) * 0.95)`.
//    At top level each back(s) becomes its own bundle, `_back_N = cache(s, 2, 1, me.t)`,
//    because the runtime's cycle breaking expects a cache to be a whole bundle. Inside
//    a spindle (whose parameters a top-level bundle can't see) it stays inline, and
//    the runtime's spindle cache inlining handles it.
//
// 2. $name(expr) tag expressions become synthetic bundles.
// Example:
//   bar[x] = foo.x * $speed(12) + $speed
// Desugars to:
//   $speed[0] = 12
//   bar[x] = foo.x * $speed.0 + $speed.0

import Foundation

public class WeftDesugar {

    public init() {}

    /// Desugar a WeftProgram: rewrite back(s), then replace tag expressions with synthetic bundles.
    public func desugar(_ program: WeftProgram) -> WeftProgram {
        let steps = StepRewriter(program: program)
        let rewritten = program.statements.map(steps.rewrite)
        let program = WeftProgram(statements: steps.closingLoops(rewritten + steps.bundles))

        // Phase 1: Collect all tag definitions from all statements
        var tagDefs: [String: Expr] = [:]  // $name -> expr (first definition wins)
        for stmt in program.statements {
            collectTags(stmt, into: &tagDefs)
        }

        // If no tags found, return program unchanged
        if tagDefs.isEmpty {
            return program
        }

        // Phase 2: Emit synthetic bundles for each tag
        var syntheticBundles: [Statement] = []
        for (name, expr) in tagDefs.sorted(by: { $0.key < $1.key }) {
            let rewrittenExpr = rewriteExpr(expr, tags: tagDefs)
            let bundle = BundleDecl(
                name: name,
                outputs: [.index(0)],
                expr: rewrittenExpr
            )
            syntheticBundles.append(.bundleDecl(bundle))
        }

        // Phase 3: Rewrite all original statements
        let rewrittenStatements = program.statements.map { rewriteStatement($0, tags: tagDefs) }

        return WeftProgram(statements: syntheticBundles + rewrittenStatements)
    }

    // MARK: - Phase 1: Collection

    private func collectTags(_ stmt: Statement, into tagDefs: inout [String: Expr]) {
        switch stmt {
        case .bundleDecl(let decl):
            collectTagsFromExpr(decl.expr, into: &tagDefs)
        case .spindleDef(let def):
            collectTagsFromBody(def.body, into: &tagDefs)
        }
    }

    private func collectTagsFromBody(_ body: [BodyStatement], into tagDefs: inout [String: Expr]) {
        for bodyStmt in body {
            switch bodyStmt {
            case .bundleDecl(let decl):
                collectTagsFromExpr(decl.expr, into: &tagDefs)
            case .returnAssign(let ret):
                collectTagsFromExpr(ret.expr, into: &tagDefs)
            case .returnList(let exprs):
                for e in exprs {
                    collectTagsFromExpr(e, into: &tagDefs)
                }
            }
        }
    }

    private func collectTagsFromExpr(_ expr: Expr, into tagDefs: inout [String: Expr]) {
        switch expr {
        case .tagExpr(let tag):
            // First definition wins
            if tagDefs[tag.name] == nil {
                tagDefs[tag.name] = tag.expr
            }
            // Also collect from the inner expression
            collectTagsFromExpr(tag.expr, into: &tagDefs)

        case .binaryOp(let op):
            collectTagsFromExpr(op.left, into: &tagDefs)
            collectTagsFromExpr(op.right, into: &tagDefs)

        case .unaryOp(let op):
            collectTagsFromExpr(op.operand, into: &tagDefs)

        case .spindleCall(let call):
            for arg in call.args {
                collectTagsFromExpr(arg, into: &tagDefs)
            }

        case .callExtract(let extract):
            collectTagsFromExpr(extract.call, into: &tagDefs)

        case .remapExpr(let remap):
            collectTagsFromExpr(remap.base, into: &tagDefs)
            for r in remap.remappings {
                collectTagsFromExpr(r.expr, into: &tagDefs)
            }

        case .bundleLit(let elements):
            for el in elements {
                collectTagsFromExpr(el, into: &tagDefs)
            }

        case .chainExpr(let chain):
            collectTagsFromExpr(chain.base, into: &tagDefs)
            for pattern in chain.patterns {
                switch pattern.content {
                case .inline(let outputs):
                    for output in outputs {
                        collectTagsFromExpr(output.value, into: &tagDefs)
                    }
                case .fullBody(let body):
                    collectTagsFromBody(body, into: &tagDefs)
                }
            }

        case .strandAccess(let access):
            if case .expr(let inner) = access.accessor {
                collectTagsFromExpr(inner, into: &tagDefs)
            }
            if case .bundleLit(let elements) = access.bundle {
                for el in elements {
                    collectTagsFromExpr(el, into: &tagDefs)
                }
            }

        case .number, .string, .identifier, .rangeExpr:
            break
        }
    }

    // MARK: - Phase 3: Rewriting

    private func rewriteStatement(_ stmt: Statement, tags: [String: Expr]) -> Statement {
        switch stmt {
        case .bundleDecl(let decl):
            return .bundleDecl(BundleDecl(
                name: decl.name,
                outputs: decl.outputs,
                expr: rewriteExpr(decl.expr, tags: tags)
            ))
        case .spindleDef(let def):
            let newBody = rewriteBody(def.body, tags: tags)
            return .spindleDef(SpindleDef(name: def.name, params: def.params, body: newBody))
        }
    }

    // MARK: - Tags

    private func rewriteBody(_ body: [BodyStatement], tags: [String: Expr]) -> [BodyStatement] {
        body.map { $0.mapExprs { rewriteExpr($0, tags: tags) } }
    }

    private func rewriteExpr(_ expr: Expr, tags: [String: Expr]) -> Expr {
        switch expr {
        case .tagExpr(let tag):
            // Replace $name(expr) with $name.0
            return .strandAccess(StrandAccess(bundle: .named(tag.name), accessor: .index(0)))

        case .identifier(let name) where name.hasPrefix("$") && tags[name] != nil:
            // Replace bare $name with $name.0
            return .strandAccess(StrandAccess(bundle: .named(name), accessor: .index(0)))

        default:
            return expr.mapChildren { rewriteExpr($0, tags: tags) }
        }
    }
}

// MARK: - back

/// Rewrites back(s) into caches; see the file header.
private final class StepRewriter {
    /// Synthetic `_back_N` bundles. They go after the program's own statements, so a
    /// signal that reads itself through back is lowered (and its width known) first.
    private(set) var bundles: [Statement] = []
    private var takenNames: Set<String>

    init(program: WeftProgram) {
        takenNames = Set(program.statements.map { stmt -> String in
            switch stmt {
            case .bundleDecl(let decl): return decl.name
            case .spindleDef(let def): return def.name
            }
        })
    }

    func rewrite(_ stmt: Statement) -> Statement {
        switch stmt {
        case .bundleDecl(let decl):
            return .bundleDecl(BundleDecl(name: decl.name, outputs: decl.outputs, expr: rewriteTopLevel(decl.expr)))
        case .spindleDef(let def):
            return .spindleDef(SpindleDef(
                name: def.name,
                params: def.params,
                body: def.body.map { $0.mapExprs(Self.rewriteInline) }
            ))
        }
    }

    /// back(s) -> a reference to a new bundle `_back_N = cache(s, 2, 1, me.t)`.
    private func rewriteTopLevel(_ expr: Expr) -> Expr {
        guard let value = Self.backArgument(expr) else {
            return expr.mapChildren(rewriteTopLevel)
        }
        let name = freshName()
        // One explicit strand: a cache is one value, and an explicit width lets the
        // signal that uses this bundle infer its own width before this one is lowered.
        bundles.append(.bundleDecl(BundleDecl(name: name, outputs: [.index(0)], expr: Self.cache(rewriteTopLevel(value)))))
        return .identifier(name)
    }

    /// back(s) -> cache(s, 2, 1, me.t), in place.
    private static func rewriteInline(_ expr: Expr) -> Expr {
        guard let value = backArgument(expr) else {
            return expr.mapChildren(rewriteInline)
        }
        return cache(rewriteInline(value))
    }

    private static func backArgument(_ expr: Expr) -> Expr? {
        guard case .spindleCall(let call) = expr, call.name == "back", call.args.count == 1 else { return nil }
        return call.args[0]
    }

    /// cache(value, historySize, tapIndex, signal): value from `tapIndex` ticks of `signal` ago.
    private static func cache(_ value: Expr) -> Expr {
        let time = Expr.strandAccess(StrandAccess(bundle: .named("me"), accessor: .name("t")))
        return .spindleCall(SpindleCall(name: "cache", args: [value, .number(2), .number(1), time]))
    }

    // MARK: Feedback loops

    /// The statements with each `_back_N` whose value leads back to `_back_N` rewritten
    /// so that its value refers to `_back_N` directly: every bundle on the loop is
    /// inlined into the value. The runtime breaks a feedback loop only when a cache's
    /// value refers to the cache's own bundle. For example `count = back(count) + 1`:
    ///
    ///     count = _back_1 + 1;  _back_1 = cache(count, ...)
    ///     count = _back_1 + 1;  _back_1 = cache(_back_1 + 1, ...)
    ///
    /// Only one-strand bundles are inlined, as back yields one strand.
    func closingLoops(_ statements: [Statement]) -> [Statement] {
        var definitions: [String: Expr] = [:]
        for case .bundleDecl(let decl) in statements where decl.outputs.count <= 1 {
            definitions[decl.name] = decl.expr
        }
        let dependencies = definitions.mapValues { Self.referencedBundles(in: $0) }

        return statements.map { stmt in
            guard case .bundleDecl(let decl) = stmt, decl.name.hasPrefix("_back_"),
                  case .spindleCall(let cache) = decl.expr else { return stmt }

            let onLoop = Self.bundles(reaching: decl.name, dependencies: dependencies)
            func inline(_ expr: Expr, path: Set<String>) -> Expr {
                if let name = Self.bundleReference(expr), onLoop.contains(name), !path.contains(name),
                   let definition = definitions[name] {
                    return inline(definition, path: path.union([name]))
                }
                return expr.mapChildren { inline($0, path: path) }
            }

            var args = cache.args
            args[0] = inline(args[0], path: [decl.name])
            return .bundleDecl(BundleDecl(
                name: decl.name,
                outputs: decl.outputs,
                expr: .spindleCall(SpindleCall(name: cache.name, args: args))
            ))
        }
    }

    /// The bundle a whole expression reads: `name` or `name.strand`.
    private static func bundleReference(_ expr: Expr) -> String? {
        switch expr {
        case .identifier(let name):
            return name
        case .strandAccess(let access):
            if case .named(let name) = access.bundle, name != "me" { return name }
            return nil
        default:
            return nil
        }
    }

    private static func referencedBundles(in expr: Expr) -> Set<String> {
        var found: Set<String> = []
        func collect(_ expr: Expr) -> Expr {
            if let name = bundleReference(expr) { found.insert(name) }
            return expr.mapChildren(collect)
        }
        _ = collect(expr)
        return found
    }

    /// Every bundle with a dependency path to `target`.
    private static func bundles(reaching target: String, dependencies: [String: Set<String>]) -> Set<String> {
        var reaching: Set<String> = []
        var frontier: Set<String> = [target]
        while !frontier.isEmpty {
            let next = Set(dependencies.compactMap { name, deps in
                !reaching.contains(name) && !deps.isDisjoint(with: frontier) ? name : nil
            })
            reaching.formUnion(next)
            frontier = next
        }
        return reaching
    }

    private func freshName() -> String {
        var n = bundles.count + 1
        while takenNames.contains("_back_\(n)") { n += 1 }
        let name = "_back_\(n)"
        takenNames.insert(name)
        return name
    }
}
