// IRExportTests.swift - Tests for JSON export of IR + backend specs

import XCTest
@testable import WEFTLib

final class IRExportTests: XCTestCase {

    func testExportGradientProgram() throws {
        let json = """
        {
            "bundles": {
                "display": {
                    "name": "display",
                    "strands": [
                        {"name": "r", "index": 0, "expr": {"type": "index", "bundle": "me", "field": "x"}},
                        {"name": "g", "index": 1, "expr": {"type": "index", "bundle": "me", "field": "y"}},
                        {"name": "b", "index": 2, "expr": {"type": "num", "value": 0.5}}
                    ]
                }
            },
            "spindles": {},
            "order": [{"bundle": "display"}],
            "resources": []
        }
        """

        let parser = IRParser()
        let program = try parser.parse(json: json)
        let input = AnalysisInput.build(from: program)

        // Should have both backends
        XCTAssertEqual(input.backends.count, 2)

        let visual = input.backends.first { $0.identifier == "visual" }!
        let audio = input.backends.first { $0.identifier == "audio" }!

        // Visual backend specs
        XCTAssertTrue(visual.hardwareOwned.contains("camera"))
        XCTAssertTrue(visual.hardwareOwned.contains("gpu"))
        XCTAssertTrue(visual.outputSinks.contains("display"))
        XCTAssertEqual(visual.coordinateSpecs["x"]?.access, "free")
        XCTAssertEqual(visual.coordinateSpecs["t"]?.access, "bound")
        XCTAssertNotNil(visual.primitiveSpecs["camera"])
        XCTAssertEqual(visual.primitiveSpecs["camera"]?.addsState, false)
        XCTAssertEqual(visual.primitiveSpecs["cache"]?.addsState, true)

        // Audio backend specs
        XCTAssertTrue(audio.hardwareOwned.contains("microphone"))
        XCTAssertTrue(audio.outputSinks.contains("play"))
        XCTAssertEqual(audio.coordinateSpecs["i"]?.access, "free")
        XCTAssertEqual(audio.coordinateSpecs["sampleRate"]?.access, "bound")

        // Program should round-trip through the export
        XCTAssertEqual(input.program.bundles.count, 1)
        XCTAssertNotNil(input.program.bundles["display"])
    }

    func testExportProducesValidJSON() throws {
        let json = """
        {
            "bundles": {
                "display": {
                    "name": "display",
                    "strands": [
                        {"name": "r", "index": 0, "expr": {"type": "num", "value": 1.0}}
                    ]
                }
            },
            "spindles": {},
            "order": [],
            "resources": []
        }
        """

        let parser = IRParser()
        let program = try parser.parse(json: json)
        let input = AnalysisInput.build(from: program)

        let jsonData = try input.exportJSON()
        XCTAssertGreaterThan(jsonData.count, 0)

        // Should be valid JSON that can be re-parsed
        let reparsed = try JSONDecoder().decode(AnalysisInput.self, from: jsonData)
        XCTAssertEqual(reparsed.program.bundles.count, 1)
        XCTAssertEqual(reparsed.backends.count, 2)
    }

    func testExportJSONString() throws {
        let program = IRProgram(
            bundles: ["test": IRBundle(name: "test", strands: [
                IRStrand(name: "v", index: 0, expr: .num(42))
            ])],
            spindles: [:],
            order: [],
            resources: []
        )

        let input = AnalysisInput.build(from: program)
        let jsonString = try input.exportJSONString()

        XCTAssertTrue(jsonString.contains("\"program\""))
        XCTAssertTrue(jsonString.contains("\"backends\""))
        XCTAssertTrue(jsonString.contains("\"visual\""))
        XCTAssertTrue(jsonString.contains("\"audio\""))
    }

    /// Print full export JSON for inspection (run with `swift test --filter testPrintExportJSON`)
    func testPrintExportJSON() throws {
        let json = """
        {
            "bundles": {
                "img": {
                    "name": "img",
                    "strands": [
                        {"name": "r", "index": 0, "expr": {"type": "builtin", "name": "camera", "args": [
                            {"type": "index", "bundle": "me", "field": "x"},
                            {"type": "index", "bundle": "me", "field": "y"},
                            {"type": "num", "value": 0}
                        ]}}
                    ]
                },
                "display": {
                    "name": "display",
                    "strands": [
                        {"name": "r", "index": 0, "expr": {"type": "index", "bundle": "img", "field": "r"}}
                    ]
                }
            },
            "spindles": {},
            "order": [{"bundle": "img"}, {"bundle": "display"}],
            "resources": []
        }
        """

        let parser = IRParser()
        let program = try parser.parse(json: json)
        let input = AnalysisInput.build(from: program)
        let output = try input.exportJSONString()
        print("\n--- EXPORT JSON ---\n\(output)\n--- END ---\n")
    }

    /// Dump crossdomain AnalysisInput JSON to ~/Desktop
    /// Run: swift test --filter testDumpToDesktop
    func testDumpToDesktop() throws {
        let crossdomainJSON = """
        {
            "bundles": {
                "amp": {
                    "name": "amp",
                    "strands": [
                        {"name": "value", "index": 0, "expr": {
                            "type": "builtin", "name": "abs",
                            "args": [{"type": "builtin", "name": "sin",
                                "args": [{"type": "binary", "op": "*",
                                    "left": {"type": "index", "bundle": "me", "field": "t"},
                                    "right": {"type": "num", "value": 3.0}}]}]
                        }}
                    ]
                },
                "play": {
                    "name": "play",
                    "strands": [
                        {"name": "left", "index": 0, "expr": {
                            "type": "binary", "op": "*",
                            "left": {"type": "builtin", "name": "sin",
                                "args": [{"type": "binary", "op": "*",
                                    "left": {"type": "binary", "op": "/",
                                        "left": {"type": "index", "bundle": "me", "field": "i"},
                                        "right": {"type": "index", "bundle": "me", "field": "sampleRate"}},
                                    "right": {"type": "num", "value": 2764.6}}]},
                            "right": {"type": "index", "bundle": "amp", "field": "value"}
                        }}
                    ]
                },
                "display": {
                    "name": "display",
                    "strands": [
                        {"name": "r", "index": 0, "expr": {"type": "index", "bundle": "amp", "field": "value"}},
                        {"name": "g", "index": 1, "expr": {"type": "index", "bundle": "me", "field": "y"}},
                        {"name": "b", "index": 2, "expr": {"type": "index", "bundle": "me", "field": "x"}}
                    ]
                }
            },
            "spindles": {},
            "order": [{"bundle": "amp"}, {"bundle": "play"}, {"bundle": "display"}],
            "resources": []
        }
        """

        let parser = IRParser()
        let program = try parser.parse(json: crossdomainJSON)
        let input = AnalysisInput.build(from: program)
        let output = try input.exportJSONString()

        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/weft-analysis-input.json")
        try output.write(to: path, atomically: true, encoding: .utf8)
        print("Wrote to \(path.path)")
    }
}
