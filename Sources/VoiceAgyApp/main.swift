import Foundation
import VoiceAgyCore

let userArgs = CLI.filterUserArguments(Array(CommandLine.arguments.dropFirst()))

if CLI.shouldRunAsCLI(userArgs) {
    exit(CLI.run(userArgs))
} else {
    if IPCClient.send(IPCRequest(cmd: "ping"), timeoutMs: 250)?.ok == true {
        // Already running in menu bar; avoid spawning duplicate icons.
        exit(0)
    }
    VoiceAgyMenuBarApp.main()
}
