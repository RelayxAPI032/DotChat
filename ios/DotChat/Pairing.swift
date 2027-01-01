import AVFoundation
import SwiftUI
import Vision
import VisionKit

struct PairingView: View {
    let onConnect: (API) -> Void

    private enum Field: Hashable { case server, code }
    @FocusState private var focused: Field?
    @State private var address = ""
    @State private var code = ""
    @State private var showingScanner = false
    @State private var cameraDenied = false
    @State private var scanned = false
    @State private var connecting = false
    @State private var errorText: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.verticalSizeClass) private var verticalSize
    @ScaledMetric(relativeTo: .largeTitle) private var iconSize: CGFloat = 56

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    introduction
                    scanAction
                    manualForm
                    connectAction
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 24)
                .padding(.top, verticalSize == .compact ? 8 : 36)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focused = nil }
                }
            }
            .sheet(isPresented: $showingScanner) {
                NavigationStack {
                    PairingScanner(onRead: readCode, onFailure: scanFailed)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("扫描配对码")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("取消") { showingScanner = false }
                            }
                        }
                }
            }
            .alert("允许使用相机", isPresented: $cameraDenied) {
                Button("手动输入", role: .cancel) {}
                Button("打开设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } message: {
                Text("要扫描配对码，请在设置中允许 DotChat 使用相机。")
            }
        }
    }

    private var introduction: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: min(iconSize, 82)))
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text("连接到 DotChat")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text("与自己的服务器配对，随时继续 Codex 对话。")
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var scanAction: some View {
        Button {
            focused = nil
            errorText = nil
            Task { await openScanner() }
        } label: {
            Label("扫描服务器二维码", systemImage: "qrcode.viewfinder")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .controlSize(.large)
        .buttonStyle(.glass)
        .disabled(connecting)
    }

    private var manualForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(scanned ? "确认服务器地址" : "或手动输入")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 12)

            VStack(spacing: 0) {
                fieldRow(icon: "server.rack") {
                    TextField("https://服务器地址", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .focused($focused, equals: .server)
                        .onSubmit { focused = .code }
                        .accessibilityLabel("HTTPS 服务器地址")
                }
                Divider().padding(.leading, 40)
                fieldRow(icon: "key") {
                    TextField("12 位配对码", text: $code)
                        .monospacedDigit()
                        .privacySensitive()
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .focused($focused, equals: .code)
                        .onChange(of: code) { _, value in
                            let digits = value.filter { $0.isASCII && $0.isNumber }
                            if digits != value { code = digits }
                        }
                }
            }
            .padding(.horizontal, 16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
            .disabled(connecting)
            .onChange(of: address) { errorText = nil }
            .onChange(of: code) { errorText = nil }

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .accessibilityElement(children: .combine)
            } else {
                Text("在服务器终端生成配对码。每个配对码仅可使用一次，10 分钟内有效。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
        }
    }

    private func fieldRow<Content: View>(icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .frame(width: 24)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            content()
        }
        .padding(.vertical, 16)
    }

    private var connectAction: some View {
        Button(action: connect) {
            HStack(spacing: 8) {
                if connecting { ProgressView().tint(Color(uiColor: .systemBackground)) }
                Text(connecting ? "正在连接…" : "连接")
                    .font(.headline)
            }
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .controlSize(.large)
        .buttonStyle(.glassProminent)
        .tint(Color(uiColor: .label))
        .disabled(address.isEmpty || code.isEmpty || connecting)
        .sensoryFeedback(.error, trigger: errorText) { _, latest in latest != nil }
    }

    private func connect() {
        guard !connecting else { return }
        focused = nil
        errorText = nil
        connecting = true
        Task {
            defer { connecting = false }
            do {
                let api = try await API.pair(address: address, code: code)
                code = ""
                onConnect(api)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func openScanner() async {
        guard DataScannerViewController.isSupported else {
            scanFailed()
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            cameraDenied = true
            return
        }
        guard DataScannerViewController.isAvailable else {
            scanFailed()
            return
        }
        showingScanner = true
    }

    private func scanFailed() {
        showingScanner = false
        errorText = "当前无法扫码，请手动输入地址和配对码。"
    }

    private struct QRPayload: Decodable { let url: String; let code: String }

    private func readCode(_ value: String) {
        showingScanner = false
        guard let pair = try? JSONDecoder().decode(QRPayload.self, from: Data(value.utf8)),
              let url = try? API.origin(pair.url),
              pair.code.count == 12, pair.code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            errorText = "无法识别此二维码，请扫描服务器终端中的 DotChat 配对码。"
            return
        }
        address = url.absoluteString
        code = pair.code
        scanned = true
    }
}

private struct PairingScanner: UIViewControllerRepresentable {
    let onRead: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        let coordinator = context.coordinator
        scanner.delegate = coordinator
        Task { @MainActor [weak scanner] in
            guard let scanner, scanner.delegate != nil else { return }
            do { try scanner.startScanning() }
            catch { coordinator.failed(scanner) }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.delegate = nil
        controller.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let view: PairingScanner
        init(_ view: PairingScanner) { self.view = view }

        func dataScanner(
            _ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                guard case .barcode(let code) = item, let value = code.payloadStringValue else { continue }
                scanner.delegate = nil
                scanner.stopScanning()
                view.onRead(value)
                return
            }
        }

        func dataScanner(
            _ scanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            failed(scanner)
        }

        func failed(_ scanner: DataScannerViewController) {
            scanner.delegate = nil
            scanner.stopScanning()
            view.onFailure()
        }
    }
}
