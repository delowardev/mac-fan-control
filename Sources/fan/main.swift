import Foundation

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch is Quit {
    exit(0)
} catch {
    printError((error as? Failure)?.message ?? error.localizedDescription)
    exit(1)
}
