import AppKit

let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--selftest") {
    guard let options = SelfTest.Options.parse(Array(arguments[(index + 1)...])) else {
        print(SelfTest.Options.usage)
        exit(2)
    }
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        await SelfTest.run(options)
        done.signal()
    }
    done.wait()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
