import AVFoundation
import SwiftUI
import UIKit
import Vision
import VisionKit

struct ISBNScannerSheetView: View {
    private enum ScannerAvailability: Equatable {
        case checking
        case ready
        case unavailable(String, opensSettings: Bool)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    let onScannedISBN: (String) -> Void

    @State private var availability: ScannerAvailability = .checking

    var body: some View {
        let palette = AppPalette.forColorScheme(colorScheme)

        NavigationStack {
            ZStack {
                switch availability {
                case .checking:
                    ProgressView("Preparing camera...")
                        .tint(palette.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.canvas.ignoresSafeArea())

                case .ready:
                    ISBNDataScannerRepresentable(
                        onRecognizedCode: { rawCode in
                            if let isbn = BookCoverFileStore.normalizedISBN(from: rawCode) {
                                onScannedISBN(isbn)
                                dismiss()
                            }
                        },
                        onUnavailable: { message in
                            availability = .unavailable(message, opensSettings: false)
                        }
                    )
                    .ignoresSafeArea()
                    .safeAreaInset(edge: .bottom) {
                        Text("Point the camera at the ISBN barcode on the back cover.")
                            .font(AppTypography.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(.black.opacity(0.68), in: Capsule())
                            .padding(.horizontal, 20)
                            .padding(.bottom, 12)
                    }

                case let .unavailable(reason, opensSettings):
                    ContentUnavailableView {
                        Label("Barcode Scanner Unavailable", systemImage: "barcode.viewfinder")
                    } description: {
                        Text(reason)
                    } actions: {
                        if opensSettings {
                            Button("Open Settings") {
                                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(settingsURL)
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas.ignoresSafeArea())
                }
            }
            .navigationTitle("Scan ISBN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
            .task {
                await resolveAvailability()
            }
        }
    }

    private func resolveAvailability() async {
        guard DataScannerViewController.isSupported else {
            availability = .unavailable(
                "Use a physical iPhone with camera support to scan ISBN barcodes, or search by title and author.",
                opensSettings: false
            )
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            availability = DataScannerViewController.isAvailable
                ? .ready
                : .unavailable("Camera scanner is currently unavailable on this device.", opensSettings: false)

        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            if granted && DataScannerViewController.isAvailable {
                availability = .ready
            } else {
                availability = .unavailable("Allow camera access in Settings to scan book ISBN barcodes.", opensSettings: true)
            }

        case .denied, .restricted:
            availability = .unavailable("Camera access is disabled. Allow camera access in Settings or enter the ISBN manually.", opensSettings: true)

        @unknown default:
            availability = .unavailable("Camera scanner is currently unavailable on this device.", opensSettings: false)
        }
    }
}

private struct ISBNDataScannerRepresentable: UIViewControllerRepresentable {
    let onRecognizedCode: (String) -> Void
    let onUnavailable: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onRecognizedCode: onRecognizedCode,
            onUnavailable: onUnavailable
        )
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {
        guard !uiViewController.isScanning, !context.coordinator.hasFailed else { return }
        do {
            try uiViewController.startScanning()
        } catch {
            context.coordinator.reportUnavailable("Camera access is required to scan book ISBN barcodes.")
        }
    }

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onRecognizedCode: (String) -> Void
        private let onUnavailable: (String) -> Void
        private var didEmit = false
        private(set) var hasFailed = false

        init(
            onRecognizedCode: @escaping (String) -> Void,
            onUnavailable: @escaping (String) -> Void
        ) {
            self.onRecognizedCode = onRecognizedCode
            self.onUnavailable = onUnavailable
        }

        func reportUnavailable(_ message: String) {
            guard !hasFailed else { return }
            hasFailed = true
            Task { @MainActor [onUnavailable] in
                onUnavailable(message)
            }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            reportUnavailable("Camera scanner stopped working. Search by title or enter the ISBN manually.")
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            handleItems(addedItems, scanner: dataScanner)
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didTapOn item: RecognizedItem
        ) {
            handleItems([item], scanner: dataScanner)
        }

        private func handleItems(_ items: [RecognizedItem], scanner: DataScannerViewController) {
            guard !didEmit else { return }
            for item in items {
                if case let .barcode(barcode) = item,
                   let payload = barcode.payloadStringValue,
                   BookCoverFileStore.normalizedISBN(from: payload) != nil {
                    didEmit = true
                    scanner.stopScanning()
                    onRecognizedCode(payload)
                    return
                }
            }
        }
    }
}
