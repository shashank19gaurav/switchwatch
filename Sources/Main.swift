import AppKit

@main
enum SwitchWatchMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let exitCode = Headless.run(arguments) {
            exit(exitCode)
        }

        let application = NSApplication.shared
        let controller = AppController()
        application.delegate = controller
        application.setActivationPolicy(.accessory)
        application.run()
    }
}
