import AppKit

if let index = CommandLine.arguments.firstIndex(of: "--selftest"), CommandLine.arguments.count > index + 1 {
    SelfTest.run(outputPath: CommandLine.arguments[index + 1])
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
