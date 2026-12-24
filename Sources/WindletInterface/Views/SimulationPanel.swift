import SwiftUI
import WindletSimulation

/// Things to do to the simulated Mac.
struct SimulationPanel: View {
    private let simulation: LiveSimulation
    @ViewState private var load: LiveSimulation.Load

    /// The panel comes and goes with the popover's screens; the simulated Mac keeps working.
    init(simulation: LiveSimulation) {
        self.simulation = simulation
        _load = ViewState(initialValue: simulation.load)
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Work", selection: $load) {
                    ForEach(LiveSimulation.Load.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: load) { simulation.load = $0 }
                HStack {
                    Menu("Cause a Problem") {
                        ForEach(LiveSimulation.Problem.allCases, id: \.self) { problem in
                            Button(problem.title) { simulation.cause(problem) }
                        }
                    }
                    .fixedSize()
                    Button("Repair", action: simulation.repair)
                }
                Text("It heats up \(Int(LiveSimulation.thermalSpeed)) times faster than usual. Everything else runs in real time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            Text("Simulated Mac")
        }
        .controlSize(.small)
    }
}
