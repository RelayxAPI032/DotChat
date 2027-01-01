import SwiftUI
import UIKit

struct ImageGenProgressCard: View {
    let started: Date
    let size: String
    let complete: Bool

    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase

    private var ratio: CGFloat {
        let parts = size.lowercased().split(omittingEmptySubsequences: false) {
            $0 == ":" || $0 == "x" || $0 == "×" || $0 == "："
        }
        guard parts.count == 2,
              let width = Double(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let height = Double(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
              width.isFinite, height.isFinite, width > 0, height > 0 else { return 1 }
        return CGFloat(min(1.85, max(0.55, width / height)))
    }

    var body: some View {
        let aspect = ratio
        let paused = complete || scenePhase != .active
        TimelineView(.animation(minimumInterval: reduced ? 1 : 1.0 / 30, paused: paused)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(started))
            let progress = percentage(elapsed)
            let caption = stage(progress)
            let bloom = reduced || complete ? 1.0 : 1 - pow(1 - unit((elapsed - 0.75) / 0.45), 3)
            VStack(alignment: .leading, spacing: 10) {
                heading(caption, elapsed: elapsed, bloom: bloom)
                GenerationDots(time: reduced || complete ? 0 : context.date.timeIntervalSinceReferenceDate,
                               bloom: bloom, maturity: reduced ? 0.96 : Double(progress) / 100)
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxWidth: min(332, 420 * aspect))
                    .overlay(alignment: .bottomTrailing) {
                        percentagePill(progress)
                            .opacity(complete ? 0 : bloom)
                            .animation(.easeOut(duration: 0.18), value: complete)
                    }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(caption)
            .accessibilityValue(complete ? "100%" : "预计进度 \(progress)%")
            // Composer supplies the tap feedback. Only signal the transition here.
            .onChange(of: elapsed >= 0.75) { _, blooming in
                guard blooming, elapsed < 1.2, !complete, !reduced, scenePhase == .active else { return }
                UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.65)
            }
        }
    }

    // The API has no intermediate percentages. Only an actual result can finish the turn.
    private func percentage(_ elapsed: Double) -> Int {
        guard !complete else { return 100 }
        let fraction = unit((elapsed - 0.8) / 20)
        return 7 + Int((89 * (1 - pow(1 - fraction, 1.8))).rounded())
    }

    private func stage(_ progress: Int) -> String {
        switch progress {
        case ..<25: "正在勾勒草图"
        case ..<50: "正在生成初稿"
        case ..<75: "正在构建场景"
        case ..<92: "完善细节"
        case ..<100: "即将完成"
        default: "已完成"
        }
    }

    private func heading(_ caption: String, elapsed: Double, bloom: Double) -> some View {
        let base = Color.primary.opacity(contrast == .increased ? 0.86 : 0.69)
        let shine = scheme == .dark || contrast == .increased ? Color.primary : Color.primary.opacity(0.54)
        let phase = reduced || complete ? 0.0 : (elapsed - 0.75) / 1.85
        let sweep = phase.truncatingRemainder(dividingBy: 1) * 1.8 - 0.4
        let highlight = LinearGradient(colors: [base, shine, base],
                                       startPoint: UnitPoint(x: sweep - 0.36, y: 0.5),
                                       endPoint: UnitPoint(x: sweep + 0.36, y: 0.5))
        return ZStack(alignment: .leading) {
            Text(caption)
                .font(.body)
                .foregroundStyle(highlight)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.22), value: caption)
                .opacity(bloom)
                .offset(y: 4 * (1 - bloom))
            if elapsed < 0.78, !reduced, !complete {
                Circle()
                    .fill(Color(red: 0, green: 122.0 / 255, blue: 1))
                    .frame(width: 14, height: 14)
                    .scaleEffect(0.92 - 0.08 * cos(elapsed * 2 * .pi / 0.78))
                    .opacity(1 - smoothStep((elapsed - 0.68) / 0.10))
            }
        }
    }

    private func percentagePill(_ progress: Int) -> some View {
        GlassEffectContainer {
            Text("\(progress)%")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .contentTransition(reduced ? .identity : .numericText())
                .animation(reduced ? nil : .easeInOut(duration: 0.14), value: progress)
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
        }
        .padding(12)
    }
}

nonisolated private func unit(_ value: Double) -> Double {
    min(1, max(0, value))
}

nonisolated private func smoothStep(_ value: Double) -> Double {
    let t = unit(value)
    return t * t * (3 - 2 * t)
}

// Both layers use the same cell centers. Only the radii change as the blue
// field gives way to the actual pixels of the image.
private struct GenerationDots: View {
    var time: Double = 0
    var bloom: Double = 1
    var maturity: Double = 0.96
    var reveal: Double?

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = scheme == .dark
        let boosted = contrast == .increased
        return Canvas(opaque: false, rendersAsynchronously: true) { [time, bloom, maturity, reveal] context, size in
            guard size.width > 0, size.height > 0, bloom > 0 else { return }
            if let reveal {
                let mask = Self.maskPath(size: size, progress: reveal)
                // Nonzero winding keeps overlapping circles solid when the gaps close.
                context.fill(mask, with: .color(.white), style: FillStyle(eoFill: false))
                return
            }
            let paths = Self.wavePaths(size: size, time: time, bloom: bloom, maturity: maturity, boosted: boosted)
            for (index, path) in paths.enumerated() where !path.isEmpty {
                let alpha = Double(index + 1) / Double(paths.count)
                let blue = dark
                    ? Color(red: 64.0 / 255, green: (130 + 26 * alpha) / 255, blue: 1)
                    : Color(red: 22.0 / 255, green: 112.0 / 255, blue: 245.0 / 255)
                context.fill(path, with: .color(blue.opacity(alpha)))
            }
        }
        .background(Color.clear)
        .accessibilityHidden(true)
    }

    nonisolated private static func grid(_ size: CGSize) -> (Int, Int, Double, Double) {
        let width = Double(size.width)
        let height = Double(size.height)
        let pitch = min(13.5, max(12.5, width / 22))
        let columns = max(1, Int((width / pitch).rounded()))
        let rows = max(1, Int((height / pitch).rounded()))
        return (columns, rows, width / Double(columns), height / Double(rows))
    }

    nonisolated private static func maskPath(size: CGSize, progress: Double) -> Path {
        let (columns, rows, dx, dy) = grid(size)
        let pitch = max(dx, dy)
        var mask = Path()
        for row in 0..<rows {
            let y = Double(row) + 0.5
            for column in 0..<columns {
                let x = Double(column) + 0.5
                let radius = pitch * maskRadius(x: x / Double(columns), y: y / Double(rows), progress: progress)
                if radius > 0 { mask.addEllipse(in: rect(x: x * dx, y: y * dy, radius: radius)) }
            }
        }
        return mask
    }

    nonisolated private static func wavePaths(size: CGSize, time: Double, bloom: Double,
                                              maturity: Double, boosted: Bool) -> [Path] {
        let (columns, rows, dx, dy) = grid(size)
        let pitch = max(dx, dy)
        let width = Double(size.width)
        let height = Double(size.height)
        // Batch by opacity so hundreds of circles need only a few draw calls.
        let levels = 24
        var paths = Array(repeating: Path(), count: levels)
        let ax = 0.55 * sin(0.88 * time)
        let ay = 0.52 * sin(0.64 * time + 0.48)
        let bx = -0.56 * sin(0.88 * time + 0.55)
        let by = -0.54 * sin(0.64 * time - 0.2)
        let drift = 0.8 * sin(time * 0.43)
        for row in 0..<rows {
            let v = Double(row) + 0.5 - Double(rows) / 2
            let y = 2 * v / Double(rows)
            for column in 0..<columns {
                let u = Double(column) + 0.5 - Double(columns) / 2
                let x = 2 * u / Double(columns)
                let distance = hypot(x, y)
                let edge = 1 - smoothStep((distance - 0.68) / 0.68)
                let feather = edge * (1 - 0.65 * smoothStep((max(abs(x), abs(y)) - 0.83) / 0.18))
                let delay = 0.25 * distance
                let grow = unit((bloom - delay) / (1 - delay))
                let a = Self.lobe(x: x - ax, y: y - ay)
                let b = Self.lobe(x: x - bx, y: y - by)
                let radial = sin(hypot(u, v) * 0.74 + time * 2.6)
                let diagonal = cos((u * 0.52 + v * 0.38) - time * 1.85 + drift)
                let wave = unit(0.16 + 0.71 * (a + b - a * b) + 0.08 * radial + 0.12 * diagonal)
                let strength = (0.45 + 0.55 * maturity) * wave
                let opacity = grow * feather * ((boosted ? 0.39 : 0.19) + 0.85 * strength)
                let level = Int((unit(opacity) * Double(levels)).rounded())
                guard level > 0 else { continue }
                let sizeFactor = 0.04 + (0.026 + 0.2 * maturity) * wave
                let radius = pitch * sizeFactor * grow * (0.48 + 0.52 * feather)
                let rect = Self.rect(x: width / 2 + u * dx, y: height / 2 + v * dy, radius: radius)
                paths[level - 1].addEllipse(in: rect)
            }
        }
        return paths
    }

    nonisolated private static func rect(x: Double, y: Double, radius: Double) -> CGRect {
        CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius)
    }

    nonisolated private static func lobe(x: Double, y: Double) -> Double {
        exp(-4.8 * (x * x + y * y))
    }

    nonisolated private static func maskRadius(x: Double, y: Double, progress: Double) -> Double {
        let left = hypot(x - 0.31, y - 0.41)
        let lowerRight = hypot(x - 0.74, y - 0.68) + 0.05
        let delay = min(0.46, 0.64 * min(left, lowerRight) + 0.06 * x)
        let local = unit((progress - delay) / (1 - delay))
        let dots = 0.42 * smoothStep(local / 0.33)
        let fusion = 0.44 * smoothStep((local - 0.52) / 0.48)
        return dots + fusion
    }
}

struct GeneratedImageCard: View {
    let store: Store
    let source: PhotoSource
    let open: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: ImageCardPreview?
    @State private var revealStart: Date?
    @State private var revealed: Bool
    @State private var failed = false
    @State private var retry = 0

    // The store seeds a decoded preview before replacing the progress row.
    // Track it weakly across LazyVStack recycling, without keeping any images alive.
    @MainActor private static let shown = NSHashTable<ImageCardPreview>(
        options: [.weakMemory, .objectPointerPersonality]
    )

    init(store: Store, source: PhotoSource, open: @escaping () -> Void) {
        self.store = store
        self.source = source
        self.open = open
        let cached = store.imageCache.cachedPreview(source)
        _preview = State(initialValue: cached)
        let unseen = cached.map { !Self.shown.contains($0) } ?? false
        let isFresh = unseen && store.messages.last?.id == source.message
        _revealed = State(initialValue: !isFresh)
    }

    var body: some View {
        Group {
            if let preview {
                completed(preview)
                    .onAppear { beginReveal(preview) }
                    .onDisappear { revealed = true }
                    .transition(.opacity)
            } else if failed {
                Button("重新加载图片", systemImage: "arrow.clockwise") { retry += 1 }
                    .buttonStyle(.glass)
            } else {
                ProgressView()
                    .accessibilityLabel("正在载入图像")
                    .frame(maxWidth: 332, minHeight: 220)
            }
        }
        .task(id: retry) { await loadHistory() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { revealed = true }
        }
    }

    private func loadHistory() async {
        guard preview == nil else { return }
        failed = false
        do {
            let loaded = try await store.imageCache.preview(source, api: store.api)
            Self.shown.add(loaded)
            try Task.checkCancellation()
            withAnimation(.easeOut(duration: 0.14)) { preview = loaded }
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func beginReveal(_ image: ImageCardPreview) {
        guard !revealed else { return }
        let firstDisplay = !Self.shown.contains(image)
        Self.shown.add(image)
        guard firstDisplay, scenePhase == .active else {
            revealed = true
            return
        }
        revealStart = .now
    }

    private func completed(_ preview: ImageCardPreview) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let originalSize = preview.display.size
        let ratio = originalSize.width / max(1, originalSize.height)
        let display = Image(uiImage: preview.display)
        return Button(action: open) {
            Color.clear
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxWidth: min(420, 420 * ratio))
                .overlay {
                    if revealed {
                        display.resizable()
                    } else {
                        materializing(display)
                    }
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.10),
                                       lineWidth: 1 / displayScale)
                        .opacity(revealed ? 1 : 0)
                        .animation(.easeOut(duration: 0.15), value: revealed)
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看生成图像")
        .overlay(alignment: .bottomTrailing) {
            actions(display)
                .padding(12)
                .scaleEffect(reduced || revealed ? 1 : 0.92, anchor: .bottomTrailing)
                .opacity(revealed ? 1 : 0)
                .animation(.easeOut(duration: 0.18), value: revealed)
                .allowsHitTesting(revealed)
                .accessibilityHidden(!revealed)
        }
    }

    private func materializing(_ image: Image) -> some View {
        TimelineView(.animation) { context in
            let elapsed = context.date.timeIntervalSince(revealStart ?? context.date)
            let progress = smoothStep(elapsed / (reduced ? 0.18 : 0.55))
            ZStack {
                if reduced || progress >= 1 {
                    image.resizable().opacity(progress)
                } else {
                    if progress < 0.45 {
                        GenerationDots(time: context.date.timeIntervalSinceReferenceDate)
                            .opacity(1 - smoothStep(pow(progress / 0.45, 1.6)))
                    }
                    image.resizable()
                        .mask { GenerationDots(reveal: progress) }
                }
            }
            .onChange(of: progress >= 1, initial: true) { _, finished in
                guard finished, !revealed else { return }
                revealed = true
                if scenePhase == .active {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            }
        }
    }

    private func actions(_ photo: Image) -> some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                if typeSize.isAccessibilitySize {
                    EditImageButton(store: store, source: source) {}
                        .labelStyle(.iconOnly)
                } else {
                    EditImageButton(store: store, source: source) {}
                }
                ShareLink(item: SharedImage(store: store, source: source), preview: SharePreview("生成图像", image: photo)) {
                    Label("分享", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                }
                .buttonBorderShape(.circle)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
    }
}
