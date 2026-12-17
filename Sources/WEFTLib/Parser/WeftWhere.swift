// WeftWhere.swift - `expr where { ... }`: definitions substituted into an expression.
//
// A where block is syntactic substitution, not scoping. Every bound name is replaced
// by its definition wherever it appears, definitions may use each other in any
// order, and a coordinate binding (`@x = ...`) applies to the whole result as a pull:
//
//     display = img where { img = load("a.png"); @x = 1 - @x }
//
// is `load("a.png")[@x = 1 - @x]`. Everything here is resolved before lowering, so
// the rest of the compiler never sees a where block.

/// The bindings of one where block, in source order.
struct WhereBlock {
    /// `name = expr` bindings.
    var names: [(name: String, value: Expr)] = []
    /// `@coord = expr` bindings, applied together as one pull.
    var coordinates: [RemapArg] = []
}

/// Thrown when where bindings refer to each other in a loop, e.g. `a = b; b = a`.
struct WhereCycleError: Error {
    /// The loop, starting and ending at the same name.
    let path: [String]
}

extension WhereBlock {
    /// `body` with every bound name replaced by its fully substituted definition, then
    /// pulled through the coordinate bindings, if there are any.
    func apply(to body: Expr) throws -> Expr {
        let definitions = Dictionary(names.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        try checkForCycles(definitions)

        var resolved: [String: Expr] = [:]
        func substitute(_ expr: Expr) -> Expr {
            guard case .identifier(let name) = expr, let definition = definitions[name] else {
                return expr.mapChildren(substitute)
            }
            if let done = resolved[name] { return done }
            let value = substitute(definition)  // terminates: no cycles
            resolved[name] = value
            return value
        }

        let substituted = substitute(body)
        guard !coordinates.isEmpty else { return substituted }
        return .remapExpr(RemapExpr(
            base: substituted,
            remappings: coordinates.map { RemapArg(domain: $0.domain, expr: substitute($0.expr)) }
        ))
    }

    /// Throws if any definition depends on itself through other bound names.
    private func checkForCycles(_ definitions: [String: Expr]) throws {
        var finished: Set<String> = []

        func visit(_ name: String, path: [String]) throws {
            if finished.contains(name) { return }
            if let start = path.firstIndex(of: name) {
                throw WhereCycleError(path: Array(path[start...]) + [name])
            }
            for dependency in boundNames(in: definitions[name]!, among: definitions) {
                try visit(dependency, path: path + [name])
            }
            finished.insert(name)
        }

        for (name, _) in names {
            try visit(name, path: [])
        }
    }
}

/// The bound names an expression refers to, in order of first appearance.
private func boundNames(in expr: Expr, among definitions: [String: Expr]) -> [String] {
    var found: [String] = []
    func collect(_ expr: Expr) -> Expr {
        if case .identifier(let name) = expr, definitions[name] != nil, !found.contains(name) {
            found.append(name)
        }
        return expr.mapChildren(collect)
    }
    _ = collect(expr)
    return found
}
