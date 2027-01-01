// Login (QR linked-device) screen.
import SwiftUI
import CoreImage.CIFilterBuiltins

struct LoginView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("WhatsApp Work")
                    .font(.title.bold())
            }

            if let qr = state.qrCode {
                linking(qr)
            } else if state.connectionState == "logged_out" {
                loggedOut
            } else {
                waiting
            }

            if let p = state.syncProgress {
                ProgressView(value: min(max(p, 0), 100), total: 100) {
                    Text("Syncing your history… \(Int(p))%")
                }
                .frame(width: 260)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            if state.qrCode == nil && state.connectionState == "logged_out" {
                await state.startLogin()
            }
        }
    }

    private func linking(_ qr: String) -> some View {
        HStack(alignment: .center, spacing: 32) {
            QRView(string: qr)
                .id(qr) // codes rotate; force a fresh view per code so it re-renders
                .frame(width: 232, height: 232)
                .padding(16)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("QR code for linking this Mac")
            VStack(alignment: .leading, spacing: 14) {
                Text("Link this Mac to your phone").font(.title3.bold())
                step(1, "Open WhatsApp on your phone.")
                step(2, "iPhone: Settings ▸ Linked Devices.\nAndroid: ⋮ menu ▸ Linked devices.")
                step(3, "Tap Link a Device and point the phone at this code.")
                Text("The code renews by itself. Your messages stay on this Mac and your phone.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 320, alignment: .leading)
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .frame(width: 20, height: 20)
                .background(Circle().fill(.quaternary))
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var loggedOut: some View {
        VStack(spacing: 12) {
            Text("Read and answer WhatsApp from your Mac. Your phone stays the main device.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Link with QR Code") { Task { await state.startLogin() } }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: 360)
    }

    private var waiting: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(state.connectionState == "linking" ? "Requesting a QR code…" : "Connecting to WhatsApp…")
                .font(.callout).foregroundStyle(.secondary)
            if state.connectionState != "linking" {
                // Escape hatch for a session that cannot connect: logging
                // out wipes it. Showing it only while "connected" hid it
                // exactly when it is needed most.
                Button("Log Out…") { state.confirmingLogout = true }
                    .buttonStyle(.bordered)
                    .help("Unlink this Mac and delete its local data")
            }
        }
    }
}

struct QRView: View {
    let string: String
    @State private var image = NSImage()

    var body: some View {
        Image(nsImage: image)
            .interpolation(.none) // crisp module edges — scanners hate blur
            .resizable()
            .scaledToFit()
            .onAppear { render() }
            .onChange(of: string) { _, _ in render() }
    }

    private func render() {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return }
        let ns = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        image = ns
    }
}
