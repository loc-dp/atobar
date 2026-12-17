import Foundation
import AtoCore
#if os(macOS)
import SwiftUI

/// What the Power Flow card says, apart from how it looks.
enum PowerFlowLogic {
    /// One line of the card. A nil value means the Mac gave no number, drawn as a dash.
    struct Row: Equatable {
        var title: String
        var value: String?
    }

    /// Below this the battery is neither charging nor discharging: current this small is measurement noise.
    static let idleWatts = 0.05

    static func rows(_ flow: PowerFlow) -> [Row] {
        var rows = [
            Row(
                title: flow.isAdapterPaused ? "Adapter (paused by AtoBar)" : "Adapter → System",
                value: flow.adapterWatts.map(format)
            ),
            batteryRow(flow.batteryWatts)
        ]
        rows += flow.rails.map { Row(title: title(of: $0.kind), value: format($0.watts)) }
        return rows
    }

    private static func batteryRow(_ watts: Double?) -> Row {
        // Without a direction there is no flow to name and no number to show.
        guard let watts else { return Row(title: "Battery", value: nil) }
        if abs(watts) < idleWatts { return Row(title: "Battery idle", value: format(0)) }
        return Row(title: watts > 0 ? "System → Battery" : "Battery → System", value: format(abs(watts)))
    }

    private static func title(of kind: PowerFlow.Rail.Kind) -> String {
        switch kind {
        case .gpu: return "GPU"
        case .cpu: return "CPU"
        case .neuralEngine: return "Neural Engine"
        case .memory: return "Memory"
        }
    }

    private static func format(_ watts: Double) -> String { String(format: "%.1f W", watts) }
}

/// Where the power goes: the adapter into the Mac, the battery in or out, and the rails that use it.
struct PowerFlowCard: View {
    let flow: PowerFlow

    var body: some View {
        PopoverCard(title: "Power Flow") {
            ForEach(PowerFlowLogic.rows(flow), id: \.title) { row in
                FactRow(label: row.title, value: row.value ?? "—")
            }
        }
    }
}
#endif
