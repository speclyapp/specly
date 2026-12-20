import Dispatch
import Foundation
import SpeclyCore
import SpeclyHTTP
import SpeclyMCP

/// CLI entry points for `specly run` and `specly check`, including clean SIGINT (exit 130) handling.
enum RunCheckCommand {
    static func runCollection(arguments: [String]) -> Int32 {
        let options: CLIRunOptions
        do {
            options = try CLIRunOptions.parse(arguments)
        } catch let error as CLIError {
            let output: CLIOutputFormat = wantsJSON(arguments) ? .json : .text
            let outcome = CLIRunner.errorOutcome(format: CLIRunner.runFormat, output: output, error: error)
            emit(outcome)
            return outcome.exitCode.rawValue
        } catch {
            let outcome = CLIRunner.errorOutcome(
                format: CLIRunner.runFormat,
                output: wantsJSON(arguments) ? .json : .text,
                error: CLIError(.usage, error.localizedDescription)
            )
            emit(outcome)
            return outcome.exitCode.rawValue
        }

        if options.showHelp {
            printRunHelp()
            return CLIExitCode.ok.rawValue
        }

        return executeWithSignalHandling(format: CLIRunner.runFormat, output: options.output) {
            let engine = makeEngine(
                workspace: options.workspace,
                allowProductionWrites: options.allowProductionWrites,
                useKeychain: options.useKeychain,
                timeoutSeconds: options.timeoutSeconds
            )
            return await CLIRunner.executeRun(options, engine: engine)
        }
    }

    static func checkSpec(arguments: [String]) -> Int32 {
        let options: CLICheckOptions
        do {
            options = try CLICheckOptions.parse(arguments)
        } catch let error as CLIError {
            let output: CLIOutputFormat = wantsJSON(arguments) ? .json : .text
            let outcome = CLIRunner.errorOutcome(format: CLIRunner.checkFormat, output: output, error: error)
            emit(outcome)
            return outcome.exitCode.rawValue
        } catch {
            let outcome = CLIRunner.errorOutcome(
                format: CLIRunner.checkFormat,
                output: wantsJSON(arguments) ? .json : .text,
                error: CLIError(.usage, error.localizedDescription)
            )
            emit(outcome)
            return outcome.exitCode.rawValue
        }

        if options.showHelp {
            printCheckHelp()
            return CLIExitCode.ok.rawValue
        }

        return executeWithSignalHandling(format: CLIRunner.checkFormat, output: options.output) {
            let engine = makeEngine(
                workspace: options.workspace,
                allowProductionWrites: options.allowProductionWrites,
                useKeychain: options.useKeychain,
                timeoutSeconds: options.timeoutSeconds
            )
            return await CLIRunner.executeCheck(options, engine: engine)
        }
    }

    private static func makeEngine(
        workspace: String?,
        allowProductionWrites: Bool,
        useKeychain: Bool,
        timeoutSeconds: Int
    ) -> WorkspaceEngine {
        let envStore = EnvironmentSecretStore()
        let secretStore: any SecretStore
        #if os(macOS)
        if useKeychain {
            secretStore = CompositeSecretStore(primary: MacOSKeychainCLISecretStore(), fallback: envStore)
        } else {
            secretStore = envStore
        }
        #else
        secretStore = envStore
        #endif

        let config = MCPServerConfig(
            defaultWorkspace: workspace,
            allowProductionWrites: allowProductionWrites,
            requestTimeout: .seconds(timeoutSeconds)
        )
        return WorkspaceEngine(config: config, transport: NIOHTTPTransport(), secrets: secretStore)
    }

    private static func executeWithSignalHandling(
        format: String,
        output: CLIOutputFormat,
        work: @escaping @Sendable () async -> CLICommandOutcome
    ) -> Int32 {
        signal(SIGINT, SIG_IGN)
        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        let group = DispatchGroup()
        let resultBox = OutcomeBox()

        group.enter()
        let task = Task.detached {
            let outcome = await work()
            resultBox.set(outcome)
            group.leave()
        }

        sigintSource.setEventHandler {
            task.cancel()
            resultBox.markInterrupted()
        }
        sigintSource.resume()
        group.wait()
        sigintSource.cancel()

        if resultBox.wasInterrupted {
            let interrupted = CLIRunner.interruptedOutcome(format: format, output: output)
            emit(interrupted)
            return CLIExitCode.interrupted.rawValue
        }
        let outcome = resultBox.get() ?? CLIRunner.errorOutcome(format: format, output: output, error: CLIError(.internal, "Command ended without result."))
        emit(outcome)
        return outcome.exitCode.rawValue
    }

    private static func wantsJSON(_ arguments: [String]) -> Bool {
        for (index, arg) in arguments.enumerated() {
            if (arg == "--output" || arg == "-o"), index + 1 < arguments.count, arguments[index + 1].lowercased() == "json" {
                return true
            }
        }
        return false
    }

    private static func emit(_ outcome: CLICommandOutcome) {
        if !outcome.stdout.isEmpty {
            FileHandle.standardOutput.write(Data(outcome.stdout.utf8))
        }
        if !outcome.stderr.isEmpty {
            FileHandle.standardError.write(Data(outcome.stderr.utf8))
        }
    }

    private static func printRunHelp() {
        let text = """
        Usage: specly run <workspace> [options]

        Runs a Specly collection with auth sessions, QuickJS scripts, OpenAPI spec validation,
        optional CSV data-driven rows, and optional concurrent load testing (p50/p95/p99).

        Options:
          -w, --workspace <path>      Collection folder path
          -e, --env <name>            Environment name
          -i, --identity <name>       Account / identity name
          -f, --folder <path>         Filter endpoints by folder prefix
          --endpoint <path|name>      Run specific endpoint (repeatable)
          -d, --data <file.csv>       CSV file for data-driven iterations ({{column}})
          -n, --iterations <count>    Number of iterations (default: 1, or CSV row count)
          -c, --concurrency <count>   Concurrent worker count for load testing (default: 1)
          -o, --output <text|json>    Output format (default: text)
          --no-scripts                Skip pre-request and post-response scripts
          --no-spec                   Skip OpenAPI response validation
          --bail, --stop-on-failure   Stop after the first failed request
          --allow-prod-writes         Allow mutating requests against production environments
          --no-keychain               Use environment secrets only (CI-safe)
          --timeout <seconds>         Per-request timeout in seconds (default: 30)
          -h, --help                  Show this help message

        Exit codes:
          0    All requests, scripts, and spec checks passed
          1    One or more requests, scripts, or spec checks failed
          2    Usage, configuration, workspace, or CSV error
          130  Interrupted by SIGINT
        """
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private static func printCheckHelp() {
        let text = """
        Usage: specly check <workspace> [options]

        Checks OpenAPI spec sync/drift, collection coverage, and optionally live contract compliance.

        Options:
          -w, --workspace <path|url>  Collection folder, OpenAPI file, or server URL
          -s, --spec <path|url>       Compare against an alternate OpenAPI spec file or URL
          -e, --env <name>            Environment name (for --live)
          -i, --identity <name>       Account / identity name (for --live)
          -f, --folder <path>         Filter endpoints by folder (for --live)
          --endpoint <path|name>      Filter specific endpoint (repeatable, for --live)
          --live                      Execute collection endpoints and validate responses against spec
          --fail-on-drift             Exit 1 if the spec changed compared to baseline
          --strict                    Exit 1 on removed operations, unmapped requests, or missing coverage
          -o, --output <text|json>    Output format (default: text)
          --allow-prod-writes         Allow mutating requests against production environments
          --no-keychain               Use environment secrets only (CI-safe)
          --timeout <seconds>         Per-request timeout in seconds (default: 30)
          -h, --help                  Show this help message

        Exit codes:
          0    Spec check passed
          1    Drift, coverage, or live contract check failed
          2    Usage, configuration, or spec load error
          130  Interrupted by SIGINT
        """
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

private final class OutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: CLICommandOutcome?
    private var interrupted = false

    func set(_ value: CLICommandOutcome) {
        lock.lock(); defer { lock.unlock() }
        outcome = value
    }

    func get() -> CLICommandOutcome? {
        lock.lock(); defer { lock.unlock() }
        return outcome
    }

    func markInterrupted() {
        lock.lock(); defer { lock.unlock() }
        interrupted = true
    }

    var wasInterrupted: Bool {
        lock.lock(); defer { lock.unlock() }
        return interrupted
    }
}
