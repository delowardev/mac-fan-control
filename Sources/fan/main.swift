import Foundation

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    printError((error as? Failure)?.message ?? error.localizedDescription)
    exit(1)
}
