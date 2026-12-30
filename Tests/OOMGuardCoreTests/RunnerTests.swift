import Foundation
import Testing
@testable import OOMGuardCore

@Test func aSampleFreesWhatItAutoreleases() {
    var config = Config()
    config.dryRun = true
    config.recorderEnabled = false
    config.notifications = false
    weak var leftover: NSObject?
    let runner = Runner(config: config) { signals in
        signals = Signals(time: 0, segments: 0, pages: 0, swapUsed: 0, headroom: 100 << 30, ram: 16 << 30)
        let object = NSObject()
        leftover = object
        _ = Unmanaged.passRetained(object).autorelease()
    }
    // An outer pool keeps the object alive unless the sample drains its own.
    autoreleasepool {
        runner.sample()
        #expect(leftover == nil)
    }
}

@Test func aMessageCannotPressKeysInTheAgentsPane() {
    #expect(Runner.typeable("python -c 'a\nb\r\nc\td' \u{1B}[A \u{03} é 日本") == "python -c 'a b c d'  [A   é 日本")
}
