import Foundation

/// Chart history for each series the coordinator keeps, supplied by a demo renderer.
/// Preview and marketing renders only.
public struct DemoHistories: Sendable {
    public var cpu: [Double]
    public var gpu: [Double]
    public var memory: [Double]
    public var memoryUsed: [Double]
    public var diskRead: [Double]
    public var diskWrite: [Double]
    public var netDown: [Double]
    public var netUp: [Double]

    public init(
        cpu: [Double], gpu: [Double], memory: [Double], memoryUsed: [Double],
        diskRead: [Double], diskWrite: [Double], netDown: [Double], netUp: [Double]
    ) {
        self.cpu = cpu
        self.gpu = gpu
        self.memory = memory
        self.memoryUsed = memoryUsed
        self.diskRead = diskRead
        self.diskWrite = diskWrite
        self.netDown = netDown
        self.netUp = netUp
    }
}
