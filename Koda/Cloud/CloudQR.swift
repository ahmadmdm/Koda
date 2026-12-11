import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI
import Vision
import VisionKit

/// This device's pairing QR code (`koda-cloud://pair?…`), drawn crisp at any size.
struct CloudQRCodeView: View {
    let text: String

    var body: some View {
        if let image = Self.image(text) {
            Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                .padding(12).background(.white, in: .rect(cornerRadius: 12))
                .accessibilityLabel(Text("Pairing QR code"))
        }
    }

    static func image(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// The camera, reading the other device's pairing QR code: VisionKit's data scanner where the
/// device supports it, AVFoundation's metadata reader otherwise. Only `koda-cloud://pair` codes
/// are taken.
struct CloudQRScanner: View {
    let found: (String) -> Void
    @State private var denied = false

    var body: some View {
        Group {
            if denied {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill").font(.largeTitle)
                    Text("Koda needs the camera to scan the code. Allow it in Settings, or type the code below.").multilineTextAlignment(.center)
                    Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                }
                .padding()
            } else if DataScannerViewController.isSupported {
                DataScannerRepresentable(found: found)
            } else {
                CaptureScannerRepresentable(found: found)
            }
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .notDetermined: denied = !(await AVCaptureDevice.requestAccess(for: .video))
            case .denied, .restricted: denied = true
            default: break
            }
        }
    }

    static func accept(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), t.hasPrefix("koda-cloud://pair?") else { return nil }
        return t
    }
}

private struct DataScannerRepresentable: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                           recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) { vc.stopScanning() }

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        private var done = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                guard !done, case .barcode(let code) = item, let link = CloudQRScanner.accept(code.payloadStringValue) else { continue }
                done = true
                scanner.stopScanning()
                found(link)
            }
        }
    }
}

private struct CaptureScannerRepresentable: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> CaptureScannerController {
        let vc = CaptureScannerController()
        vc.found = found
        return vc
    }

    func updateUIViewController(_ vc: CaptureScannerController, context: Context) {}
}

final class CaptureScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var found: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var done = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
        setRunning(true)
    }

    /// AVCaptureSession blocks while it starts and stops: off the main thread.
    private func setRunning(_ on: Bool) {
        nonisolated(unsafe) let s = session
        DispatchQueue.global(qos: .userInitiated).async { if on { s.startRunning() } else { s.stopRunning() } }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        setRunning(false)
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let values = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        MainActor.assumeIsolated {
            guard !done, let link = values.lazy.compactMap(CloudQRScanner.accept).first else { return }
            done = true
            setRunning(false)
            found?(link)
        }
    }
}
