import SwiftUI
import AVFoundation
import Vision
import PhotosUI

/// 扫码 / 相册识别 / 粘贴导入书源。识别到内容后交给调用方处理 URL、legado:// 深链或 JSON。
struct QRCodeImportView: View {
    @Environment(\.dismiss) private var dismiss
    let onCode: (String) -> Void

    @State private var mode = 0
    @State private var photoItem: PhotosPickerItem?
    @State private var manualText = ""
    @State private var message: String?
    @State private var cameraDenied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("导入方式", selection: $mode) {
                    Text("扫描").tag(0)
                    Text("相册").tag(1)
                    Text("粘贴").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                if mode == 0 {
                    scanner
                } else if mode == 1 {
                    photoPanel
                } else {
                    pastePanel
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .navigationTitle("扫码导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("好") { message = nil }
            } message: {
                Text(message ?? "")
            }
            .onChange(of: photoItem) { item in
                guard let item else { return }
                Task { await decodePhoto(item) }
            }
        }
    }

    private var scanner: some View {
        VStack(spacing: 12) {
            if cameraDenied {
                VStack(spacing: 10) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("没有相机权限，可改用相册或粘贴。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 300)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 16)
            } else {
                CameraQRScanner(
                    onCode: { code in
                        onCode(code)
                        dismiss()
                    },
                    onError: { error in
                        if error.contains("权限") { cameraDenied = true }
                        message = error
                    }
                )
                .frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.5), lineWidth: 1)
                )
                .padding(.horizontal, 16)
            }
            Text("将书源二维码放入取景框，识别后会自动导入。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var photoPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("从相册选择包含二维码的图片")
                .font(.subheadline)
            PhotosPicker(selection: $photoItem, matching: .images) {
                Label("选择图片", systemImage: "photo")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }

    private var pastePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("粘贴 JSON、HTTP(S) 链接或 legado:// 导入链接")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $manualText)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .frame(minHeight: 260)
                .padding(8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            Button {
                let text = manualText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                onCode(text)
                dismiss()
            } label: {
                Text("导入")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16)
    }

    private func decodePhoto(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data),
              let cgImage = image.cgImage else {
            message = "读取图片失败"
            return
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let code = request.results?.first?.payloadStringValue, !code.isEmpty else {
                message = "图片中没有识别到二维码"
                return
            }
            onCode(code)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

private final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

private struct CameraQRScanner: UIViewRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode, onError: onError)
    }

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.start(on: view)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: CameraPreviewView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let onCode: (String) -> Void
        let onError: (String) -> Void
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "panghu.qr.camera")
        private var handled = false

        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode
            self.onError = onError
        }

        func start(on view: CameraPreviewView) {
            view.previewLayer.session = session
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                guard granted else {
                    DispatchQueue.main.async { self.onError("没有相机权限") }
                    return
                }
                self.queue.async { self.configure(view: view) }
            }
        }

        private func configure(view: CameraPreviewView) {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                DispatchQueue.main.async { self.onError("相机不可用") }
                return
            }
            session.beginConfiguration()
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
            }
            session.commitConfiguration()
            session.startRunning()
        }

        func stop() {
            queue.async {
                if self.session.isRunning { self.session.stopRunning() }
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !handled,
                  let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let value = object.stringValue, !value.isEmpty else { return }
            handled = true
            onCode(value)
        }
    }
}
