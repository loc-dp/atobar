//
// atobar-fanctl: the only part of AtoBar that runs as root.
// Installed by Scripts/install-fan-helper.sh, which also adds a sudoers rule so
// the AtoBar app can run it with `sudo -n` without a password prompt.
// It accepts only the commands below. Fan speeds are clamped to the fan's limits, and the
// battery commands name an operation, never an SMC key or value.
import AtoFanControlKit
import Foundation
import SMCKit

/// Raised whenever the commands change, so the app can tell that an installed helper is too old. 1 is the first release's.
let helperVersion = 1

func fail(_ message: String, code: Int32) -> Never {
    // Unlike FileHandle, this does not crash when stderr is closed.
    fputs("atobar-fanctl: \(message)\n", stderr)
    exit(code)
}

func usage() -> Never {
    fail(
        "usage: atobar-fanctl status | set <fan-index> <rpm> | auto | helper-version | probe-caps | read-temp"
            + " | battery-restore | battery-session",
        code: 64
    )
}

func requireRoot() {
    guard geteuid() == 0 else { fail("this command must run as root", code: 77) }
}

func openSMC() -> SMCConnection {
    guard let smc = SMCConnection() else { fail("cannot open AppleSMC", code: 69) }
    return smc
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }

switch command {
case "status":
    let fans = SMCFanControl(smc: openSMC())
    guard args.count == 1 else { usage() }
    for fan in fans.fans() {
        print(String(
            format: "fan %d: %.0f rpm (min %.0f, max %.0f) %@",
            fan.index, fan.currentRPM, fan.minRPM, fan.maxRPM, fan.isManual ? "manual" : "auto"
        ))
    }

case "set":
    let fans = SMCFanControl(smc: openSMC())
    guard args.count == 3, let index = Int(args[1]), let rpm = Double(args[2]), rpm.isFinite else { usage() }
    requireRoot()
    do {
        let applied = try fans.setTargetRPM(fan: index, rpm: rpm)
        print(String(format: "fan %d set to %.0f rpm", index, applied))
    } catch {
        fail("\(error)", code: 1)
    }

case "auto":
    let fans = SMCFanControl(smc: openSMC())
    guard args.count == 1 else { usage() }
    requireRoot()
    guard fans.restoreAutomatic() else { fail("could not restore automatic fan control", code: 1) }
    print("fans restored to automatic")

case "helper-version":
    guard args.count == 1 else { usage() }
    print(helperVersion)

case "probe-caps":
    guard args.count == 1 else { usage() }
    let hardware = SMCBatteryControl(smc: openSMC()).hardware
    for (name, present) in [
        ("discharge", hardware.canDischarge),
        ("inhibit", hardware.canInhibitCharge),
        ("cap", hardware.canCapCharge),
        ("hardware-80", hardware.hasHardware80),
        ("led", hardware.hasLED)
    ] {
        print("\(name) \(present ? "yes" : "no")")
    }

case "read-temp":
    guard args.count == 1 else { usage() }
    guard let celsius = SMCBatteryControl(smc: openSMC()).temperature() else {
        fail("cannot read the battery temperature", code: 1)
    }
    print(String(format: "%.1f", celsius))

case "battery-restore":
    guard args.count == 1 else { usage() }
    requireRoot()
    // A caller that closed stdout must not end the process before its work is reported by the exit code.
    signal(SIGPIPE, SIG_IGN)
    // Ignores the session lock on purpose: this is the way out when a session is stuck.
    guard SMCBatteryControl(smc: openSMC()).restoreAll() else {
        fail("could not restore every battery setting", code: 1)
    }
    print("battery restored")

case "battery-session":
    guard args.count == 1 else { usage() }
    requireRoot()
    let hardware = MacBatteryHardware(control: SMCBatteryControl(smc: openSMC()))
    do {
        try BatterySessionRunner(hardware: hardware).run()
    } catch let failure as SessionStartFailure {
        fail(failure.message, code: failure.exitCode)
    } catch {
        fail("\(error)", code: 1)
    }

default:
    usage()
}
