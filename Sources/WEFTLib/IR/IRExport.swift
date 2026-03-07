// IRExport.swift - Export IR + backend specs as JSON for external analysis tools

import Foundation

// MARK: - Export Types

/// Complete input for an external analysis tool: raw IR program + backend configuration.
public struct AnalysisInput: Codable {
    public let program: IRProgram
    public let backends: [BackendSpec]

    public init(program: IRProgram, backends: [BackendSpec]) {
        self.program = program
        self.backends = backends
    }
}

/// Static description of a backend's analysis-relevant configuration.
/// Captures everything needed to run annotation propagation and partitioning
/// without access to the Swift runtime.
public struct BackendSpec: Codable {
    public let identifier: String
    public let hardwareOwned: [String]
    public let outputSinks: [String]
    public let coordinateSpecs: [String: DimensionSpec]
    public let primitiveSpecs: [String: PrimitiveSpecExport]

    public init(
        identifier: String,
        hardwareOwned: [String],
        outputSinks: [String],
        coordinateSpecs: [String: DimensionSpec],
        primitiveSpecs: [String: PrimitiveSpecExport]
    ) {
        self.identifier = identifier
        self.hardwareOwned = hardwareOwned
        self.outputSinks = outputSinks
        self.coordinateSpecs = coordinateSpecs
        self.primitiveSpecs = primitiveSpecs
    }
}

public struct DimensionSpec: Codable {
    public let name: String
    public let access: String  // "free" or "bound"

    public init(name: String, access: String) {
        self.name = name
        self.access = access
    }

    public init(from dimension: IRDimension) {
        self.name = dimension.name
        self.access = dimension.access.rawValue
    }
}

public struct PrimitiveSpecExport: Codable {
    public let name: String
    public let outputDomain: [DimensionSpec]
    public let hardwareRequired: [String]
    public let addsState: Bool

    public init(name: String, outputDomain: [DimensionSpec], hardwareRequired: [String], addsState: Bool) {
        self.name = name
        self.outputDomain = outputDomain
        self.hardwareRequired = hardwareRequired
        self.addsState = addsState
    }

    public init(from spec: PrimitiveSpec) {
        self.name = spec.name
        self.outputDomain = spec.outputDomain.map { DimensionSpec(from: $0) }
        self.hardwareRequired = spec.hardwareRequired.map { $0.exportString }
        self.addsState = spec.addsState
    }
}

// MARK: - Analysis Output (full pipeline results)

/// Complete output of the Swift analysis pipeline, for diffchecking against external tools.
public struct AnalysisOutput: Codable {
    public let signals: [SignalExport]
    public let bundles: [BundleAnnotation]
    public let swatches: [SwatchExport]
    public let dependencies: [String: [String]]
}

public struct SignalExport: Codable {
    public let name: String
    public let domain: [DimensionSpec]
    public let hardware: [String]
    public let stateful: Bool
    public let pure: Bool
}

public struct BundleAnnotation: Codable {
    public let name: String
    public let backends: [String]
    public let hardware: [String]
    public let pure: Bool
    public let isSink: Bool
}

public struct SwatchExport: Codable {
    public let backend: String
    public let bundles: [String]
    public let inputBuffers: [String]
    public let outputBuffers: [String]
    public let isSink: Bool
}

extension AnalysisOutput {
    /// Run the full analysis pipeline and build the export
    public static func build(from program: IRProgram, registry: BackendRegistry = .shared) -> AnalysisOutput {
        // 1. Dependency graph
        let graph = DependencyGraph()
        graph.build(from: program)

        // 3. Annotation pass
        let allCoordinateSpecs = MetalBackend.coordinateSpecs
            .merging(AudioBackend.coordinateSpecs) { (visual, _) in visual }
        let allPrimitiveSpecs = MetalBackend.primitiveSpecs
            .merging(AudioBackend.primitiveSpecs) { (visual, _) in visual }

        let annotationPass = AnnotationPass(
            program: program,
            coordinateSpecs: allCoordinateSpecs,
            primitiveSpecs: allPrimitiveSpecs
        )
        let annotations = annotationPass.annotate()

        // 4. Partition into swatches
        let partitioner = Partitioner(
            program: program,
            graph: graph,
            annotations: annotations,
            registry: registry
        )
        let swatchGraph = partitioner.partition()

        // 5. Export signals
        let signalExports = annotations.signals.keys.sorted().map { key -> SignalExport in
            let sig = annotations.signals[key]!
            return SignalExport(
                name: sig.name,
                domain: sig.domain.map { DimensionSpec(from: $0) },
                hardware: sig.hardware.map { $0.exportString }.sorted(),
                stateful: sig.stateful,
                pure: sig.isPure
            )
        }

        // 6. Export bundle annotations (derive backends from swatch assignments)
        let bundleExports = program.bundles.keys.sorted().map { name -> BundleAnnotation in
            let hw = annotations.bundleHardware(name)
            let sinkBackend = registry.backendFor(sink: name)
            let assignedBackends = swatchGraph.swatches
                .filter { $0.bundles.contains(name) }
                .map { $0.backend }
                .sorted()
            return BundleAnnotation(
                name: name,
                backends: assignedBackends,
                hardware: hw.map { $0.exportString }.sorted(),
                pure: annotations.isPure(name),
                isSink: sinkBackend != nil
            )
        }

        // 7. Export swatches
        let swatchExports = (swatchGraph.topologicalSort() ?? swatchGraph.swatches).map { swatch in
            SwatchExport(
                backend: swatch.backend,
                bundles: swatch.bundles.sorted(),
                inputBuffers: swatch.inputBuffers.sorted(),
                outputBuffers: swatch.outputBuffers.sorted(),
                isSink: swatch.isSink
            )
        }

        // 8. Export dependency graph
        let depExport = Dictionary(uniqueKeysWithValues:
            graph.dependencies.map { ($0.key, $0.value.sorted()) }
        )

        return AnalysisOutput(
            signals: signalExports,
            bundles: bundleExports,
            swatches: swatchExports,
            dependencies: depExport
        )
    }

    public func exportJSON(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        return try encoder.encode(self)
    }

    public func exportJSONString(prettyPrinted: Bool = true) throws -> String {
        let data = try exportJSON(prettyPrinted: prettyPrinted)
        guard let string = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "IRExport", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to convert JSON data to string"
            ])
        }
        return string
    }
}

// MARK: - Hardware Export Helper

extension IRHardware {
    /// String representation for JSON export
    var exportString: String {
        switch self {
        case .camera: return "camera"
        case .microphone: return "microphone"
        case .speaker: return "speaker"
        case .gpu: return "gpu"
        case .custom(let value): return value
        }
    }
}

// MARK: - Building from Registry

extension BackendSpec {
    /// Build a BackendSpec from a registered Backend type
    public static func from<B: Backend>(_ type: B.Type) -> BackendSpec {
        let coordSpecs: [String: DimensionSpec]
        if let metalType = type as? MetalBackend.Type {
            coordSpecs = metalType.coordinateSpecs.mapValues { DimensionSpec(from: $0) }
        } else if let audioType = type as? AudioBackend.Type {
            coordSpecs = audioType.coordinateSpecs.mapValues { DimensionSpec(from: $0) }
        } else {
            // Fallback: build from coordinateFields with unknown access
            coordSpecs = Dictionary(uniqueKeysWithValues:
                type.coordinateFields.map { ($0, DimensionSpec(name: $0, access: "free")) }
            )
        }

        let primSpecs: [String: PrimitiveSpecExport]
        if let metalType = type as? MetalBackend.Type {
            primSpecs = metalType.primitiveSpecs.mapValues { PrimitiveSpecExport(from: $0) }
        } else if let audioType = type as? AudioBackend.Type {
            primSpecs = audioType.primitiveSpecs.mapValues { PrimitiveSpecExport(from: $0) }
        } else {
            primSpecs = [:]
        }

        let sinks = type.bindings.compactMap { binding -> String? in
            if case .output(let output) = binding {
                return output.bundleName
            }
            return nil
        }

        return BackendSpec(
            identifier: type.identifier,
            hardwareOwned: type.hardwareOwned.map { $0.exportString },
            outputSinks: sinks,
            coordinateSpecs: coordSpecs,
            primitiveSpecs: primSpecs
        )
    }
}

extension AnalysisInput {
    /// Build an AnalysisInput from an IRProgram using the shared BackendRegistry
    public static func build(from program: IRProgram, registry: BackendRegistry = .shared) -> AnalysisInput {
        let specs = registry.allBackendTypes.values.map { type in
            BackendSpec.from(type)
        }
        return AnalysisInput(program: program, backends: specs)
    }

    /// Serialize to JSON data
    public func exportJSON(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        }
        return try encoder.encode(self)
    }

    /// Serialize to JSON string
    public func exportJSONString(prettyPrinted: Bool = true) throws -> String {
        let data = try exportJSON(prettyPrinted: prettyPrinted)
        guard let string = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "IRExport", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to convert JSON data to string"
            ])
        }
        return string
    }
}
