// specly: the command line (run, mock, check, health, import, mcp). Runs on macOS and Linux.
import Foundation
import SpeclyCore

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "run":
    let subArgs = Array(arguments.dropFirst())
    // Keep SpeclyRunner report formats (--format pretty|markdown|junit, --out, --delay-ms, JSON data files)
    // working alongside the P0 CLI runner (--output json envelope, --concurrency load tests, CSV, SIGINT 130).
    let wantsLegacyReport = subArgs.contains("--format")
        || subArgs.contains("--out")
        || subArgs.contains("--delay-ms")
        || subArgs.contains(where: { $0.lowercased().hasSuffix(".json") })
    let wantsP0Runner = subArgs.contains("--output")
        || subArgs.contains("-c")
        || subArgs.contains("--concurrency")
        || subArgs.contains("--endpoint")
        || subArgs.contains("--bail")
    if wantsLegacyReport && !wantsP0Runner {
        final class ExitCodeBox: @unchecked Sendable {
            var code: Int32 = 0
        }
        let exitBox = ExitCodeBox()
        let group = DispatchGroup()
        group.enter()
        Task.detached {
            exitBox.code = await RunCommand.run(arguments: subArgs)
            group.leave()
        }
        group.wait()
        exit(exitBox.code)
    } else {
        exit(RunCheckCommand.runCollection(arguments: subArgs))
    }

case "check":
    exit(RunCheckCommand.checkSpec(arguments: Array(arguments.dropFirst())))

case "mcp":
    let subArgs = Array(arguments.dropFirst())
    let group = DispatchGroup()
    group.enter()
    Task.detached {
        await MCPCommand.run(arguments: subArgs)
        group.leave()
    }
    group.wait()

case "dev-auth-server":
    // Hidden: a local server for live auth checks (see DevAuthServer.swift).
    do {
        try DevAuthServer.run(arguments: Array(arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write(Data("dev-auth-server: \(error)\n".utf8))
        exit(1)
    }

default:
    print("specly (collection format \(CollectionFormat.current))")
    print("Subcommands: run, check, mcp")
}
