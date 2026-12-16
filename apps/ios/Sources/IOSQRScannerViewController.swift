import UIKit
import AVFoundation

/// Native `AVCaptureSession` camera QR scanner for instant Tailscale host pairing (`superspace://pair?...`).
/// Gracefully reports unavailable camera / permission states on Simulator or denied devices so the user
/// can always fall back cleanly to manual Tailscale URL + 6-digit pairing code entry.
final class IOSQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScannedPayload: ((String) -> Void)?

    private let sessionQueue = DispatchQueue(label: "sh.superspace.ios.qr-scanner")
    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didEmitResult = false

    private let reticleView = UIView()
    private let statusLabel = UILabel()
    private let cancelButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.03, green: 0.035, blue: 0.045, alpha: 1.0)
        setupOverlayUI()
        configureCameraIfAvailable()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopCaptureSession()
    }

    private func setupOverlayUI() {
        let headerBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        headerBlur.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerBlur)

        let titleLabel = UILabel()
        titleLabel.text = "Scan Host QR"
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.setTitle("Cancel", for: .normal)
        cancelButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        cancelButton.setTitleColor(.white, for: .normal)
        cancelButton.addTarget(self, action: #selector(handleCancel), for: .touchUpInside)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        headerBlur.contentView.addSubview(titleLabel)
        headerBlur.contentView.addSubview(cancelButton)

        reticleView.backgroundColor = .clear
        reticleView.layer.cornerRadius = 22
        reticleView.layer.borderWidth = 1.5
        reticleView.layer.borderColor = UIColor.white.withAlphaComponent(0.75).cgColor
        reticleView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(reticleView)

        statusLabel.text = "Point at the QR code shown by Superspace on your Mac"
        statusLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        statusLabel.textColor = UIColor.white.withAlphaComponent(0.84)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            headerBlur.topAnchor.constraint(equalTo: view.topAnchor),
            headerBlur.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerBlur.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerBlur.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 52),

            titleLabel.centerXAnchor.constraint(equalTo: headerBlur.contentView.centerXAnchor),
            titleLabel.bottomAnchor.constraint(equalTo: headerBlur.contentView.bottomAnchor, constant: -14),

            cancelButton.leadingAnchor.constraint(equalTo: headerBlur.contentView.leadingAnchor, constant: 18),
            cancelButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            cancelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            reticleView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            reticleView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),
            reticleView.widthAnchor.constraint(equalToConstant: 240),
            reticleView.heightAnchor.constraint(equalToConstant: 240),

            statusLabel.topAnchor.constraint(equalTo: reticleView.bottomAnchor, constant: 24),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28)
        ])
    }

    private func configureCameraIfAvailable() {
        #if targetEnvironment(simulator)
        statusLabel.text = "Camera QR scanning requires a physical iPhone or iPad. Tap Cancel to enter your Tailscale URL and 6-digit pairing code."
        return
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startCaptureSession()
                    } else {
                        self.statusLabel.text = "Camera access was denied. Enable Camera in Settings or tap Cancel to pair manually."
                    }
                }
            }
        default:
            statusLabel.text = "Camera access is unavailable. Tap Cancel to enter your Tailscale URL and 6-digit code manually."
        }
        #endif
    }

    private func startCaptureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let session = AVCaptureSession()
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                DispatchQueue.main.async {
                    self.statusLabel.text = "Camera unavailable on this device. Tap Cancel to pair manually."
                }
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            output.metadataObjectTypes = [.qr]

            self.captureSession = session
            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
            }
            session.startRunning()
        }
    }

    private func stopCaptureSession() {
        let session = captureSession
        captureSession = nil
        sessionQueue.async {
            if session?.isRunning == true {
                session?.stopRunning()
            }
        }
    }

    @objc private func handleCancel() {
        stopCaptureSession()
        dismiss(animated: true)
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didEmitResult else { return }
        for obj in metadataObjects {
            guard let readable = obj as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let raw = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            didEmitResult = true
            let haptic = UINotificationFeedbackGenerator()
            haptic.notificationOccurred(.success)
            stopCaptureSession()
            let callback = onScannedPayload
            dismiss(animated: true) {
                callback?(raw)
            }
            return
        }
    }
}
