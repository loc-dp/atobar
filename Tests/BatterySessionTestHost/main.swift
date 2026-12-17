//
// Runs a battery session in a process of its own, so tests can send it real signals and watch it exit.
// The hardware is a fake that reports each call on stderr. Never shipped, and no product of the package.
//
// usage: BatterySessionTestHost <lock-path> [slow-restore] [fast-clock]
// fast-clock: the session's clock runs 50 times as fast, so its 30 s limit passes in 0.6 s.
import AtoFanControlKit
import Foundation
import SMCKit

final class ReportingHardware: BatterySessionHardware {
    private let slowRestore: Bool

    init(slowRestore: Bool) {
        self.slowRestore = slowRestore
    }

    private func report(_ call: String) {
        fputs("\(call)\n", stderr)
    }

    func setAdapterCut(_ cut: Bool) throws {
        if !cut && slowRestore {
            report("restoring")
            usleep(300_000)
        }
        report(cut ? "adapter cut" : "adapter on")
    }

    func setChargeInhibited(_ on: Bool) throws { report("inhibit \(on)") }
    func setChargeCap(_ percent: Int) throws { report("cap \(percent)") }
    func setHardware80(_ on: Bool) throws { report("hardware-80 \(on)") }
    func setLED(_ led: MagSafeLED) throws { report("led \(led.rawValue)") }
    func setSleepDisabled(_ on: Bool) throws { report("sleep-disabled \(on)") }
    var isSleepDisabled: Bool? { false }
    var batteryPercent: Int? { 90 }
    var isLidClosed: Bool { false }
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { exit(64) }
do {
    let hardware = ReportingHardware(slowRestore: arguments.contains("slow-restore"))
    let clockSpeed: TimeInterval = arguments.contains("fast-clock") ? 50 : 1
    try BatterySessionRunner(
        hardware: hardware,
        lockPath: arguments[1],
        tickInterval: clockSpeed > 1 ? .milliseconds(20) : .seconds(5),
        awakeSeconds: { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 * clockSpeed }
    ).run()
} catch {
    fputs("\(error)\n", stderr)
    exit((error as? SessionStartFailure)?.exitCode ?? 1)
}
