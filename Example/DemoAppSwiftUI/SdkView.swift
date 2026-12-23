import SwiftUI
import Coralogix

struct SdkView: View {
    @State private var toastMessage: String?

    var body: some View {
        List {
            Button {
                toastMessage = "Selected: SDK Shutdown"
                CoralogixRumManager.shared.sdk.shutdown()
            } label: {
                DemoRow(icon: "power", title: "SDK Shutdown", subtitle: "Stop the Coralogix SDK")
            }

            Button {
                toastMessage = "Selected: Update Labels"
                CoralogixRumManager.shared.sdk.set(labels: ["item3": "playstation 4", "itemPrice": 400])
            } label: {
                DemoRow(icon: "tag", title: "Update Labels", subtitle: "Set custom session labels")
            }

            Button {
                toastMessage = "Selected: Report Mobile Vitals"
                CoralogixRumManager.shared.sdk.reportMobileVitalsMeasurement(
                    type: "custom metric", value: 10.0, units: "ms"
                )
            } label: {
                DemoRow(icon: "chart.xyaxis.line", title: "Report Mobile Vitals", subtitle: "Custom performance measurement")
            }

            Button {
                toastMessage = "Selected: Custom Labels Log"
                CoralogixRumManager.shared.sdk.log(
                    severity: .info,
                    message: "Custom labels",
                    labels: ["im custom label": "label value", "thats wrong": 0]
                )
            } label: {
                DemoRow(icon: "tag.circle", title: "Custom Labels Log", subtitle: "Log message with custom labels")
            }

            Button {
                toastMessage = "Selected: Custom Measurement"
                CoralogixRumManager.shared.sdk.sendCustomMeasurement(name: "LSD", value: 43.0)
            } label: {
                DemoRow(icon: "gauge.with.dots.needle.67percent", title: "Custom Measurement", subtitle: "Send custom metric data")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("SDK Functions")
        .navigationBarTitleDisplayMode(.large)
        .trackCXView(name: "SDK Functions")
        .toast(message: $toastMessage)
    }
}
