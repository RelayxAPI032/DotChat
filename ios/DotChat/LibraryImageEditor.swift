import SwiftUI

enum LibraryImageTool: String {
    case resize = "调整大小", markup = "标注", erase = "移除"
}

struct LibraryStroke: Sendable {
    var points: [CGPoint]
    let ink: UIColor
    let width: CGFloat

    // Unit coordinates preserve the selection when the phone rotates.
    func path(in size: CGSize) -> CGPath {
        let path = CGMutablePath()
        for (index, point) in points.enumerated() {
            let position = CGPoint(x: point.x * size.width, y: point.y * size.height)
            if index == 0 {
                path.move(to: position)
                path.addLine(to: CGPoint(x: position.x + 0.01, y: position.y))
            } else { path.addLine(to: position) }
        }
        return path
    }

    @concurrent static func render(_ image: UIImage, size: CGSize, strokes: [Self]) async throws -> Data {
        try Task.checkCancellation()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let result = renderer.pngData { context in
            image.draw(in: CGRect(origin: .zero, size: size))
            let cg = context.cgContext
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for stroke in strokes {
                cg.setStrokeColor(stroke.ink.cgColor)
                cg.setLineWidth(stroke.width * min(size.width, size.height))
                cg.addPath(stroke.path(in: size))
                cg.strokePath()
            }
        }
        try Task.checkCancellation()
        return result
    }
}

struct LibraryImageEditor: View {
    let image: UIImage
    let tool: LibraryImageTool
    let cancel: () -> Void
    let complete: (Data) -> Void
    @State private var strokes: [LibraryStroke] = []
    @State private var current: LibraryStroke?
    @State private var color = Color.red
    @State private var scale: CGFloat = 0.75
    @State private var thickness: CGFloat = 0.016
    @State private var rendering = false
    @State private var failure: String?

    private var output: CGSize {
        let factor = tool == .resize ? scale : 1
        return CGSize(width: max(1, (image.size.width * factor).rounded()),
                      height: max(1, (image.size.height * factor).rounded()))
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("取消", action: cancel).buttonStyle(.glass)
                Spacer()
                Text(tool.rawValue).font(.headline)
                Spacer()
                Button(tool == .erase ? "继续编辑" : "存为副本") { rendering = true }
                    .buttonStyle(.glassProminent)
                    .disabled(tool == .resize ? output == image.size : strokes.isEmpty)
            }.padding(.horizontal, 14)
            GeometryReader { proxy in
                let fit = min(proxy.size.width / image.size.width, proxy.size.height / image.size.height)
                let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
                Image(uiImage: image).resizable()
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        if tool != .resize { drawing(size) }
                    }
                    .clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if tool == .resize {
                Text("\(Int(output.width)) × \(Int(output.height)) 像素")
                    .font(.headline).monospacedDigit()
                Slider(value: $scale, in: 0.1...max(1, min(2, 3072 / max(image.size.width, image.size.height))), step: 0.01)
                    .accessibilityLabel("等比缩放")
                Text("等比调整后保存到资料库，原图保留。").font(.footnote)
            } else {
                HStack(spacing: 18) {
                    Button("撤销", systemImage: "arrow.uturn.backward") {
                        if !strokes.isEmpty { strokes.removeLast() }
                    }.buttonStyle(.glass).disabled(strokes.isEmpty)
                    if tool == .markup {
                        ColorPicker("画笔颜色", selection: $color, supportsOpacity: false).labelsHidden()
                    }
                    Slider(value: $thickness, in: 0.005...0.1).accessibilityLabel("画笔粗细")
                }
                Text(tool == .erase
                     ? "涂选要移除的物体。继续后可检查原图、选区和提示词，发送后由图像模型处理。"
                     : "在图上绘制标记。副本按预览尺寸保存，原图保留。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Color.black.ignoresSafeArea()).environment(\.colorScheme, .dark)
        .disabled(rendering)
        .overlay { if rendering { ProgressView().padding().glassEffect() } }
        .task(id: rendering) {
            guard rendering else { return }
            defer { rendering = false }
            do {
                let data = try await LibraryStroke.render(image, size: output, strokes: strokes)
                try Task.checkCancellation()
                if tool != .erase && data.count > ImageGenService.maxBytes {
                    failure = "副本超过 12 MiB，请先缩小图片再保存。"
                } else { complete(data) }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .alert("无法保存", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }

    private func drawing(_ size: CGSize) -> some View {
        let lines = current.map { strokes + [$0] } ?? strokes
        return Canvas { context, bounds in
            for line in lines {
                let style = StrokeStyle(lineWidth: line.width * min(bounds.width, bounds.height),
                                        lineCap: .round, lineJoin: .round)
                context.stroke(Path(line.path(in: bounds)), with: .color(Color(uiColor: line.ink)), style: style)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { event in
            guard size.width > 0, size.height > 0 else { return }
            let point = CGPoint(x: min(1, max(0, event.location.x / size.width)),
                                y: min(1, max(0, event.location.y / size.height)))
            if current == nil {
                let ink = tool == .erase ? UIColor.systemPink.withAlphaComponent(0.65) : UIColor(color)
                current = LibraryStroke(points: [], ink: ink, width: tool == .erase ? thickness * 3 : thickness)
            }
            current?.points.append(point)
        }.onEnded { _ in
            if let current { strokes.append(current) }
            current = nil
        })
    }
}
