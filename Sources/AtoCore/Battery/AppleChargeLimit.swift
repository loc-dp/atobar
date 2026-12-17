import Foundation
import ObjectiveC

public enum ChargeLimitError: Error, Equatable {
    /// This Mac, or this version of macOS, offers no charge limit.
    case unavailable
    /// PowerUI refused the call, or the value is not one it offers.
    case refused(String)
    /// PowerUI accepted the value but never read it back.
    case notConfirmed
}

/// What macOS's Optimized Battery Charging (OBC) says about holding the battery back.
public struct OptimizedCharging: Equatable, Sendable {
    /// OBC holds the charge now.
    public var isEngaged: Bool
    /// When macOS expects to charge to full, nil when it does not say.
    public var until: Date?
    /// macOS lets a charge start now, as "Charge to Full Now" in the battery menu does.
    public var canOverride: Bool

    public init(isEngaged: Bool, until: Date?, canOverride: Bool) {
        self.isEngaged = isEngaged
        self.until = until
        self.canOverride = canOverride
    }
}

/// A battery charge limit that macOS itself enforces.
public protocol ChargeLimiting: Sendable {
    /// The limits this Mac offers, ascending. Empty when it offers none.
    func availableLimits() async -> [Int]
    /// 100 when the limit is off.
    func currentLimit() async throws -> Int
    /// 100 turns the limit off. Returns once the new value has been read back.
    func setLimit(_ percent: Int) async throws
    /// What Optimized Battery Charging does now. nil when this macOS cannot say: it lacks the calls, or the call
    /// failed. Never throws, because an unknown state leaves everything as it was.
    func optimizedCharging() async -> OptimizedCharging?
    /// Asks macOS to charge now, as "Charge to Full Now" does. Throws `unavailable` when this macOS lacks the call.
    func overrideOptimizedCharging() async throws
    /// Whether macOS has Optimized Battery Charging on, as the System Settings switch shows it. nil when this macOS
    /// lacks the calls to read or change it, or Optimized Battery Charging is not supported.
    func isOptimizedChargingEnabled() async -> Bool?
    /// Turns Optimized Battery Charging on or off, like the System Settings switch. Throws `unavailable` when this
    /// macOS lacks the calls.
    func setOptimizedCharging(enabled: Bool) async throws
}

extension ChargeLimiting {
    /// A limiter that knows nothing of Optimized Battery Charging.
    public func optimizedCharging() async -> OptimizedCharging? { nil }
    public func overrideOptimizedCharging() async throws { throw ChargeLimitError.unavailable }
    public func isOptimizedChargingEnabled() async -> Bool? { nil }
    public func setOptimizedCharging(enabled: Bool) async throws { throw ChargeLimitError.unavailable }
}

/// The PowerUI calls the rules below depend on, so the rules run against a fake in tests. Every method
/// blocks, and `AppleChargeLimit` calls them from its own queue only.
protocol PowerUIAccess: AnyObject {
    func isSupported() -> Bool
    /// Whatever PowerUI lists as the available limits, not yet checked.
    func availableLimitsObject() throws -> Any?
    func limit() throws -> Int
    func isEnabled() throws -> Bool
    func setLimit(_ percent: Int) throws
    /// What Optimized Battery Charging does now. nil when this macOS lacks the calls, so the limit works without
    /// them.
    func optimizedCharging() throws -> OptimizedCharging?
    /// Starts a charge now past Optimized Battery Charging. Throws `PowerUICallMissing` without the call.
    func overrideOptimizedCharging() throws
    /// nil when this macOS lacks the calls to read, enable and disable it, or does not support it.
    func optimizedChargingEnabled() throws -> Bool?
    /// Throws `PowerUICallMissing` without the calls.
    func setOptimizedCharging(enabled: Bool) throws
}

extension PowerUIAccess {
    func optimizedCharging() throws -> OptimizedCharging? { nil }
    func overrideOptimizedCharging() throws { throw PowerUICallMissing() }
    func optimizedChargingEnabled() throws -> Bool? { nil }
    func setOptimizedCharging(enabled: Bool) throws { throw PowerUICallMissing() }
}

/// This macOS has no usable PowerUI call for it.
struct PowerUICallMissing: Error {}

struct PowerUIFailure: Error, Equatable {
    let message: String
}

/// The charge limit macOS offers in System Settings on Macs that have `PowerUISmartChargeClient`.
/// Reading and setting it needs no root.
///
/// PowerUI is a private framework, so nothing here is assumed to stay as it is. A missing class, selector
/// or an unexpected method signature makes the limit unavailable instead of crashing. PowerUI is loaded on
/// the first call, and every call runs on one private serial queue, never on the caller's actor.
public final class AppleChargeLimit: ChargeLimiting, @unchecked Sendable {
    /// Reads of the limit after a set before the set counts as lost: one straight away, then one every
    /// 100 ms for 2 s. The value can take a moment to read back.
    static let confirmationReads = 21
    static let confirmationInterval: TimeInterval = 0.1
    static let queueLabel = "app.atolab.bar.chargelimit"

    private enum Loaded {
        case notTried
        case missing
        case ready(PowerUIAccess)
    }

    // A caller may have to wait for a set, so it runs at the priority of something the user waits for.
    private let queue = DispatchQueue(label: AppleChargeLimit.queueLabel, qos: .userInitiated)
    private let makeAccess: () -> PowerUIAccess?
    private let pause: () -> Void
    /// Only touched on `queue`.
    private var loaded = Loaded.notTried

    public convenience init() {
        self.init(makeAccess: { PowerUIClient.load() }, pause: { Thread.sleep(forTimeInterval: Self.confirmationInterval) })
    }

    /// `makeAccess` runs once, on the queue. `pause` runs between the reads that confirm a set.
    init(makeAccess: @escaping () -> PowerUIAccess?, pause: @escaping () -> Void) {
        self.makeAccess = makeAccess
        self.pause = pause
    }

    // MARK: ChargeLimiting

    public func availableLimits() async -> [Int] {
        await onQueue { self.offeredLimits() ?? [] }
    }

    public func currentLimit() async throws -> Int {
        try await onQueueThrowing { try self.readCurrentLimit() }
    }

    public func setLimit(_ percent: Int) async throws {
        try await onQueueThrowing { try self.write(percent) }
    }

    public func optimizedCharging() async -> OptimizedCharging? {
        await onQueue { self.readOptimizedCharging() }
    }

    public func overrideOptimizedCharging() async throws {
        try await onQueueThrowing { try self.overrideHold() }
    }

    public func isOptimizedChargingEnabled() async -> Bool? {
        await onQueue { self.readOptimizedChargingEnabled() }
    }

    public func setOptimizedCharging(enabled: Bool) async throws {
        try await onQueueThrowing { try self.writeOptimizedCharging(enabled) }
    }

    // MARK: Rules (on the queue)

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    private func onQueueThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func access() -> PowerUIAccess? {
        switch loaded {
        case .ready(let access):
            return access
        case .missing:
            return nil
        case .notTried:
            guard let made = makeAccess() else {
                loaded = .missing
                return nil
            }
            loaded = .ready(made)
            return made
        }
    }

    /// Nil when the limit is unavailable here, empty when PowerUI is there but lists nothing usable or
    /// cannot be asked.
    private func offeredLimits() -> [Int]? {
        guard let access = access(), access.isSupported() else { return nil }
        return (try? listedLimits(access)) ?? []
    }

    private func listedLimits(_ access: PowerUIAccess) throws -> [Int] {
        do {
            return Self.parseLimits(try access.availableLimitsObject())
        } catch let failure as PowerUIFailure {
            throw ChargeLimitError.refused(failure.message)
        }
    }

    private func readCurrentLimit() throws -> Int {
        guard let access = access(), access.isSupported() else { throw ChargeLimitError.unavailable }
        do {
            guard try access.isEnabled() else { return 100 }
            return try access.limit()
        } catch let failure as PowerUIFailure {
            throw ChargeLimitError.refused(failure.message)
        }
    }

    /// A call that fails says nothing, which is the same as not asking.
    private func readOptimizedCharging() -> OptimizedCharging? {
        guard let access = access() else { return nil }
        return (try? access.optimizedCharging()) ?? nil
    }

    private func readOptimizedChargingEnabled() -> Bool? {
        guard let access = access() else { return nil }
        return (try? access.optimizedChargingEnabled()) ?? nil
    }

    private func writeOptimizedCharging(_ enabled: Bool) throws {
        guard let access = access() else { throw ChargeLimitError.unavailable }
        do {
            try access.setOptimizedCharging(enabled: enabled)
        } catch is PowerUICallMissing {
            throw ChargeLimitError.unavailable
        } catch let failure as PowerUIFailure {
            throw ChargeLimitError.refused(failure.message)
        }
    }

    private func overrideHold() throws {
        guard let access = access() else { throw ChargeLimitError.unavailable }
        do {
            try access.overrideOptimizedCharging()
        } catch is PowerUICallMissing {
            throw ChargeLimitError.unavailable
        } catch let failure as PowerUIFailure {
            throw ChargeLimitError.refused(failure.message)
        }
    }

    private func write(_ percent: Int) throws {
        guard let access = access(), access.isSupported() else { throw ChargeLimitError.unavailable }
        // PowerUI would reject it too, but a value it does not offer should never reach it.
        guard try listedLimits(access).contains(percent) else {
            throw ChargeLimitError.refused("\(percent)% is not a charge limit this Mac offers")
        }
        do {
            try access.setLimit(percent)
        } catch let failure as PowerUIFailure {
            throw ChargeLimitError.refused(failure.message)
        }
        for read in 0..<Self.confirmationReads {
            if read > 0 { pause() }
            if isConfirmed(percent, access) { return }
        }
        throw ChargeLimitError.notConfirmed
    }

    /// 100 means the limit is off, so it is confirmed by that. Any other value is only confirmed while the
    /// limit is on, because a stored value says nothing about a limit that is not applied. A read that
    /// fails counts as not yet confirmed: the value can be unreadable for a moment after a set.
    private func isConfirmed(_ percent: Int, _ access: PowerUIAccess) -> Bool {
        let enabled = try? access.isEnabled()
        if percent == 100, enabled == false { return true }
        if percent != 100, enabled != true { return false }
        return (try? access.limit()) == percent
    }

    /// PowerUI lists the limits as an array or a set of numbers. Any other shape, or a list that holds
    /// something other than numbers, is taken as the framework having changed: no limits.
    static func parseLimits(_ object: Any?) -> [Int] {
        let items: [Any]
        if let array = object as? NSArray {
            items = array.map { $0 }
        } else if let set = object as? NSSet {
            items = set.map { $0 }
        } else {
            return []
        }
        var limits = Set<Int>()
        for item in items {
            guard let number = item as? NSNumber else { return [] }
            guard let value = Int(exactly: number.doubleValue), (1...100).contains(value) else { continue }
            limits.insert(value)
        }
        return limits.sorted()
    }
}

// MARK: - PowerUI

/// Calls `PowerUISmartChargeClient` through typed implementations, after checking that each method has
/// the return and argument types it is called with. Apple may change the framework, and a call through
/// the wrong signature would corrupt memory rather than fail.
final class PowerUIClient: PowerUIAccess {
    private typealias ErrorSlot = UnsafeMutablePointer<Unmanaged<AnyObject>?>
    private typealias Allocator = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias Initializer = @convention(c) (Unmanaged<AnyObject>, Selector, NSString) -> Unmanaged<AnyObject>?
    private typealias ReadFlag = @convention(c) (AnyObject, Selector) -> ObjCBool
    private typealias ReadByte = @convention(c) (AnyObject, Selector, ErrorSlot?) -> UInt8
    private typealias ReadWord = @convention(c) (AnyObject, Selector, ErrorSlot?) -> UInt64
    private typealias ReadObject = @convention(c) (AnyObject, Selector, ErrorSlot?) -> Unmanaged<AnyObject>?
    private typealias WriteByte = @convention(c) (AnyObject, Selector, UInt8, ErrorSlot?) -> ObjCBool
    private typealias FlagCall = @convention(c) (AnyObject, Selector, ErrorSlot?) -> ObjCBool
    private typealias ReadHold = @convention(c) (
        AnyObject, Selector, UnsafeMutablePointer<ObjCBool>?, UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<ObjCBool>?, ErrorSlot?
    ) -> ObjCBool

    private static let frameworkPath = "/System/Library/PrivateFrameworks/PowerUI.framework/PowerUI"
    private static let className = "PowerUISmartChargeClient"
    private static let clientName = "AtoBar"

    private let instance: AnyObject
    private let supportedCall: ReadFlag
    private let limitCall: ReadByte
    private let enabledCall: ReadWord
    private let availableCall: ReadObject
    private let setCall: WriteByte
    /// The Optimized Battery Charging calls. A macOS without them, or with them changed, still has the limit.
    private let holdCall: ReadHold?
    private let deadlineCall: ReadObject?
    private let overrideCall: FlagCall?
    /// Only all of these together make the switch: reading it and both ways of changing it, on a Mac that supports it.
    private let smartCalls: (isEnabled: ReadWord, enable: FlagCall, disable: FlagCall, isSupported: ReadFlag?)?

    private static let supportedSelector = sel_registerName("isMCLSupported")
    private static let limitSelector = sel_registerName("getMCLLimitWithError:")
    private static let enabledSelector = sel_registerName("isMCLCurrentlyEnabled:")
    private static let availableSelector = sel_registerName("availableChargeLimitsWithError:")
    private static let setSelector = sel_registerName("setMCLLimit:error:")
    private static let holdSelector = sel_registerName("isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:")
    private static let deadlineSelector = sel_registerName("fullChargeDeadline:")
    private static let overrideSelector = sel_registerName("temporarilyDisableSmartCharging:")
    private static let smartEnabledSelector = sel_registerName("isSmartChargingCurrentlyEnabled:")
    private static let smartEnableSelector = sel_registerName("enableSmartCharging:")
    private static let smartDisableSelector = sel_registerName("disableSmartCharging:")
    private static let smartSupportedSelector = sel_registerName("isOBCSupported")

    /// Nil when PowerUI, its client class or any method this needs is missing or differs.
    static func load() -> PowerUIClient? {
        // The handle is kept for the life of the process; the class below lives in it.
        guard dlopen(frameworkPath, RTLD_NOW) != nil else { return nil }
        return PowerUIClient(clientClass: NSClassFromString(className), name: clientName)
    }

    /// The class is a parameter so tests can stand in for PowerUI's.
    init?(clientClass: AnyClass?, name: String) {
        guard let clientClass,
              let allocation = class_getClassMethod(clientClass, sel_registerName("alloc")).map(method_getImplementation),
              let initializer = Self.implementation(clientClass, "initWithClientName:", returns: ["@"], arguments: ["@"]),
              let supported = Self.implementation(clientClass, "isMCLSupported", returns: Self.boolTypes, arguments: []),
              let limit = Self.implementation(clientClass, "getMCLLimitWithError:", returns: ["C"], arguments: ["^@"]),
              let enabled = Self.implementation(clientClass, "isMCLCurrentlyEnabled:", returns: ["Q"], arguments: ["^@"]),
              let available = Self.implementation(clientClass, "availableChargeLimitsWithError:", returns: ["@"], arguments: ["^@"]),
              let set = Self.implementation(clientClass, "setMCLLimit:error:", returns: Self.boolTypes, arguments: ["C", "^@"])
        else { return nil }

        // `alloc` returns an object the caller owns, `init` consumes it and returns one the caller owns.
        // Nothing here retains or releases the allocated one, so ownership passes straight through.
        let allocate = unsafeBitCast(allocation, to: Allocator.self)
        guard let allocated = allocate(clientClass, sel_registerName("alloc")) else { return nil }
        let initialize = unsafeBitCast(initializer, to: Initializer.self)
        guard let made = initialize(allocated, sel_registerName("initWithClientName:"), name as NSString) else { return nil }
        instance = made.takeRetainedValue()
        supportedCall = unsafeBitCast(supported, to: ReadFlag.self)
        limitCall = unsafeBitCast(limit, to: ReadByte.self)
        enabledCall = unsafeBitCast(enabled, to: ReadWord.self)
        availableCall = unsafeBitCast(available, to: ReadObject.self)
        setCall = unsafeBitCast(set, to: WriteByte.self)
        // Optional: `BOOL *` is `^B` on Apple silicon and `^c` on Intel.
        let flag = Self.boolTypes.map { "^" + $0 }
        holdCall = Self.implementation(
            clientClass, "isOBCEngaged:chargeLimit:chargingOverrideAllowed:withError:", returns: Self.boolTypes,
            argumentChoices: [flag, ["^Q"], flag, ["^@"]]
        ).map { unsafeBitCast($0, to: ReadHold.self) }
        deadlineCall = Self.implementation(clientClass, "fullChargeDeadline:", returns: ["@"], arguments: ["^@"])
            .map { unsafeBitCast($0, to: ReadObject.self) }
        overrideCall = Self.implementation(
            clientClass, "temporarilyDisableSmartCharging:", returns: Self.boolTypes, arguments: ["^@"]
        ).map { unsafeBitCast($0, to: FlagCall.self) }
        if let isEnabled = Self.implementation(
                clientClass, "isSmartChargingCurrentlyEnabled:", returns: ["Q"], arguments: ["^@"]),
           let enable = Self.implementation(clientClass, "enableSmartCharging:", returns: Self.boolTypes, arguments: ["^@"]),
           let disable = Self.implementation(clientClass, "disableSmartCharging:", returns: Self.boolTypes, arguments: ["^@"]) {
            // Without a usable `isOBCSupported` nothing says that it is unsupported.
            let supported = Self.implementation(clientClass, "isOBCSupported", returns: Self.boolTypes, arguments: [])
            smartCalls = (
                unsafeBitCast(isEnabled, to: ReadWord.self), unsafeBitCast(enable, to: FlagCall.self),
                unsafeBitCast(disable, to: FlagCall.self), supported.map { unsafeBitCast($0, to: ReadFlag.self) }
            )
        } else {
            smartCalls = nil
        }
    }

    // MARK: PowerUIAccess

    func isSupported() -> Bool {
        autoreleasepool { supportedCall(instance, Self.supportedSelector).boolValue }
    }

    func availableLimitsObject() throws -> Any? {
        let (object, failure) = call { slot in availableCall(instance, Self.availableSelector, slot)?.takeUnretainedValue() }
        if let failure { throw PowerUIFailure(message: failure) }
        return object
    }

    func limit() throws -> Int {
        let (value, failure) = call { slot in limitCall(instance, Self.limitSelector, slot) }
        if let failure { throw PowerUIFailure(message: failure) }
        return Int(value)
    }

    func isEnabled() throws -> Bool {
        let (value, failure) = call { slot in enabledCall(instance, Self.enabledSelector, slot) }
        if let failure { throw PowerUIFailure(message: failure) }
        return value != 0
    }

    func setLimit(_ percent: Int) throws {
        guard let byte = UInt8(exactly: percent) else { throw PowerUIFailure(message: "\(percent) does not fit a charge limit") }
        let (done, failure) = call { slot in setCall(instance, Self.setSelector, byte, slot).boolValue }
        guard done else { throw PowerUIFailure(message: failure ?? "PowerUI refused the limit") }
    }

    func optimizedCharging() throws -> OptimizedCharging? {
        guard let holdCall else { return nil }
        var isEngaged = ObjCBool(false)
        var chargeLimit: UInt64 = 0
        var canOverride = ObjCBool(false)
        let (ok, failure) = call { slot in
            withUnsafeMutablePointer(to: &isEngaged) { engaged in
                withUnsafeMutablePointer(to: &chargeLimit) { limit in
                    withUnsafeMutablePointer(to: &canOverride) { allowed in
                        holdCall(instance, Self.holdSelector, engaged, limit, allowed, slot).boolValue
                    }
                }
            }
        }
        guard ok else { throw PowerUIFailure(message: failure ?? "PowerUI could not say") }
        return OptimizedCharging(
            isEngaged: isEngaged.boolValue, until: isEngaged.boolValue ? deadline() : nil, canOverride: canOverride.boolValue
        )
    }

    func overrideOptimizedCharging() throws {
        guard let overrideCall else { throw PowerUICallMissing() }
        let (done, failure) = call { slot in overrideCall(instance, Self.overrideSelector, slot).boolValue }
        guard done else { throw PowerUIFailure(message: failure ?? "PowerUI refused to charge now") }
    }

    func optimizedChargingEnabled() throws -> Bool? {
        guard let smartCalls else { return nil }
        if let supported = smartCalls.isSupported, !autoreleasepool(invoking: { supported(instance, Self.smartSupportedSelector).boolValue }) {
            return nil
        }
        let (value, failure) = call { slot in smartCalls.isEnabled(instance, Self.smartEnabledSelector, slot) }
        if let failure { throw PowerUIFailure(message: failure) }
        return value != 0
    }

    func setOptimizedCharging(enabled: Bool) throws {
        guard let smartCalls else { throw PowerUICallMissing() }
        let (selector, change) = enabled
            ? (Self.smartEnableSelector, smartCalls.enable) : (Self.smartDisableSelector, smartCalls.disable)
        let (done, failure) = call { slot in change(instance, selector, slot).boolValue }
        guard done else { throw PowerUIFailure(message: failure ?? "PowerUI refused to change Optimized Battery Charging") }
    }

    /// nil when macOS has no deadline to give, or gives something other than a date.
    private func deadline() -> Date? {
        guard let deadlineCall else { return nil }
        let (date, _) = call { slot in
            (deadlineCall(instance, Self.deadlineSelector, slot)?.takeUnretainedValue() as? NSDate).map { $0 as Date }
        }
        return date
    }

    // MARK: Plumbing

    /// Runs one call with an error slot. The error comes back autoreleased, so it is turned into a string
    /// before the pool drains.
    private func call<T>(_ body: (ErrorSlot) -> T) -> (value: T, failure: String?) {
        autoreleasepool {
            var slot: Unmanaged<AnyObject>?
            let value = withUnsafeMutablePointer(to: &slot) { body($0) }
            let failure = slot.map { Self.describe($0.takeUnretainedValue()) }
            return (value, failure)
        }
    }

    private static func describe(_ error: AnyObject) -> String {
        (error as? NSError)?.localizedDescription ?? String(describing: error)
    }

    /// BOOL is `bool` on Apple Silicon and `signed char` on Intel.
    private static let boolTypes = ["B", "c"]

    /// The method's implementation, or nil when the class lacks it or its return or argument types (after
    /// the receiver and selector) differ from these type-encoding characters.
    private static func implementation(
        _ cls: AnyClass, _ name: String, returns: [String], arguments: [String]
    ) -> IMP? {
        implementation(cls, name, returns: returns, argumentChoices: arguments.map { [$0] })
    }

    /// Each argument may have any of its choices, as BOOL does.
    private static func implementation(
        _ cls: AnyClass, _ name: String, returns: [String], argumentChoices arguments: [[String]]
    ) -> IMP? {
        guard let method = class_getInstanceMethod(cls, sel_registerName(name)),
              method_getNumberOfArguments(method) == UInt32(arguments.count + 2),
              returns.contains(encoding(of: method_copyReturnType(method)))
        else { return nil }
        for (index, expected) in arguments.enumerated() {
            guard expected.contains(encoding(of: method_copyArgumentType(method, UInt32(index + 2)))) else { return nil }
        }
        return method_getImplementation(method)
    }

    /// Takes ownership of the malloc'd string a type query returns, and drops the qualifiers
    /// (const, in, out and so on) that can precede the type.
    private static func encoding(of copied: UnsafeMutablePointer<CChar>?) -> String {
        guard let copied else { return "" }
        defer { free(copied) }
        return String(String(cString: copied).drop { "rnNoORV".contains($0) })
    }
}
