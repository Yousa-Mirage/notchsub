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

if let index = arguments.firstIndex(of: "--summarize") {
    guard let options = SummaryTool.Options.parse(Array(arguments[(index + 1)...])) else {
        print(SummaryTool.Options.usage)
        exit(2)
    }
    let status = SummaryTool.Status()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        status.code = await SummaryTool.run(options)
        done.signal()
    }
    done.wait()
    exit(status.code)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
