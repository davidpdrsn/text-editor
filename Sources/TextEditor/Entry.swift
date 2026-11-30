import AppKit

@main
enum Main {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--list-scenarios") {
            print(Scenario.allCases.map(\.rawValue).joined(separator: "\n"))
            return
        }
        if let index = arguments.firstIndex(of: "--render") {
            Render.run(Array(arguments[(index + 1)...]))
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
