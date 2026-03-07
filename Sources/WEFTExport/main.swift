// weft-export — CLI tool to compile .weft source and emit AnalysisInput JSON

import Foundation
import WEFTLib

// MARK: - Helpers

func stderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func usage() -> Never {
    stderr("""
    Usage: weft-export [options] [file.weft]

    Compiles WEFT source and exports JSON for analysis.
    Reads from stdin if no file path is given.

    Modes:
      (default)    Export AnalysisInput (raw IR + backend specs)
      --analyze    Run full pipeline: annotations, ownership, swatches

    Options:
      --compact    Omit pretty-printing (single-line JSON)
      --stdlib     Prepend the standard library before compiling
      --help       Show this help message
    """)
    exit(0)
}

func fatal(_ message: String) -> Never {
    stderr("error: \(message)")
    exit(1)
}

// MARK: - Argument Parsing

var filePath: String?
var compact = false
var includeStdlib = false
var analyze = false

var args = Array(CommandLine.arguments.dropFirst())
while let arg = args.first {
    switch arg {
    case "--help", "-h":
        usage()
    case "--compact":
        compact = true
        args.removeFirst()
    case "--stdlib":
        includeStdlib = true
        args.removeFirst()
    case "--analyze":
        analyze = true
        args.removeFirst()
    default:
        if arg.hasPrefix("-") {
            fatal("unknown option: \(arg)")
        }
        filePath = arg
        args.removeFirst()
    }
}

// MARK: - Read Source

let source: String
let sourcePath: String

if let path = filePath {
    let absolutePath = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
    guard FileManager.default.fileExists(atPath: absolutePath) else {
        fatal("file not found: \(absolutePath)")
    }
    do {
        source = try String(contentsOfFile: absolutePath, encoding: .utf8)
    } catch {
        fatal("could not read file: \(error.localizedDescription)")
    }
    sourcePath = absolutePath
} else {
    // Read from stdin
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
        fatal("no input (provide a file path or pipe weft source to stdin)")
    }
    source = text
    sourcePath = "<stdin>"
}

// MARK: - Compile

let compiler = WeftCompiler()
compiler.includeStdlib = includeStdlib
compiler.verbose = false

let program: IRProgram
do {
    program = try compiler.compile(source, path: sourcePath)
} catch {
    fatal(error.localizedDescription)
}

// MARK: - Export

do {
    let json: String
    if analyze {
        let output = AnalysisOutput.build(from: program)
        json = try output.exportJSONString(prettyPrinted: !compact)
    } else {
        let input = AnalysisInput.build(from: program)
        json = try input.exportJSONString(prettyPrinted: !compact)
    }
    print(json)
} catch {
    fatal("JSON encoding failed: \(error.localizedDescription)")
}
