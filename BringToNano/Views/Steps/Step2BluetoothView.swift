import SwiftUI

struct Step2BluetoothView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(title: "Connect over Bluetooth",
                           instructions: "On the Nano Cortex, hold EXIT and CAPTURE together for 1 second. The app connects by itself.")
                status
                if app.ble.isReady {
                    Details {
                        InfoRow(label: "Device", value: app.ble.peripheralName ?? "Nano Cortex")
                        InfoRow(label: "Firmware", value: app.ble.firmwareVersion ?? "not reported")
                    }
                }
                HStack {
                    switch app.ble.state {
                    case .failed, .idle:
                        Button("Retry") { app.ble.retry() }
                    case .scanning, .connecting, .discovering:
                        Button("Cancel search") { app.ble.disconnect() }
                    default:
                        EmptyView()
                    }
                }
                StatusBadge(kind: .warning, text: "Close Cortex Cloud or other editors first: the Nano Cortex talks to one app at a time.")
                Spacer()
            }
            .frame(maxWidth: 360)

            NanoDiagramView(mode: .pairing(connected: app.ble.isReady))
                .frame(maxWidth: .infinity)
        }
        .onAppear { if !app.ble.isReady { app.ble.start() } }
    }

    @ViewBuilder
    private var status: some View {
        switch app.ble.state {
        case .ready:
            StatusBadge(kind: .ok, text: "Connected")
        case .failed(let why):
            StatusBadge(kind: .error, text: why)
        case .poweredOff, .unauthorized, .unsupported:
            StatusBadge(kind: .error, text: app.ble.state.description)
        case .idle:
            StatusBadge(kind: .info, text: "Bluetooth paused")
        default:
            StatusBadge(kind: .pending, text: app.ble.state.description)
        }
    }
}
