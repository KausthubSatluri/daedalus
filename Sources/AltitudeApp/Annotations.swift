import AppKit
import AltitudeCore
import SwiftUI

/// A transparent, click-through window over the main display for drawings, notes and the agent's cursor.
/// It only takes mouse events while the pointer is over a drawing, so its hover "X" can be clicked.
@MainActor
final class AnnotationController {
    static let shared = AnnotationController()
    private var window: NSWindow?
    private var monitors: [Any] = []
    let hover = HoverState()

    func setUp() {
        guard let screen = NSScreen.screens.first else { return }
        let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver - 1
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.contentView = NSHostingView(rootView: AnnotationCanvas(hover: hover).environmentObject(AppModel.shared))
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
        window = w
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.follow(nil) }
        }
    }

    /// Moves the drawing layer to the display the agent is watching (`display`: its global top-left bounds).
    func follow(_ display: CGRect?) {
        if let display { shown = display }
        let screen = NSScreen.screens.first { s in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return CGDisplayBounds(id).origin == shown.origin
        } ?? NSScreen.screens.first
        guard let screen else { return }
        window?.setFrame(screen.frame, display: true)
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        hover.origin = CGDisplayBounds(id).origin
    }
    private var shown = CGRect.zero

    /// Mouse tracking runs only while drawings exist (no idle event handling = battery friendly).
    func drawingsChanged(_ list: [Annotation]) {
        if list.isEmpty {
            monitors.forEach(NSEvent.removeMonitor); monitors = []
            hover.id = nil; window?.ignoresMouseEvents = true
            return
        }
        guard monitors.isEmpty else { return }
        let handler: (NSEvent) -> Void = { [weak self] _ in Task { @MainActor in self?.track() } }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: handler) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { e in handler(e); return e }) { monitors.append(l) }
    }

    private func track() {
        guard let screen = NSScreen.screens.first else { return }
        let m = NSEvent.mouseLocation
        let p = CGPoint(x: m.x, y: screen.frame.maxY - m.y)   // to top-left coordinates
        let hit = AppModel.shared.annotations.last { Self.bounds($0).insetBy(dx: -14, dy: -14).contains(p) }
        if hover.id != hit?.id { withAnimation(.easeOut(duration: 0.12)) { hover.id = hit?.id } }
        window?.ignoresMouseEvents = hit == nil
    }

    static func bounds(_ a: Annotation) -> CGRect {
        let p = a.points.first ?? .zero
        switch a.kind {
        case .label: return CGRect(x: p.x, y: p.y - 4, width: CGFloat(a.text.count) * 12 + 20, height: 40)
        case .arrow:
            let q = a.points.count > 1 ? a.points[1] : p
            return CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(q.x - p.x), height: abs(q.y - p.y)).insetBy(dx: -8, dy: -8)
        case .circle: return CGRect(x: p.x - a.radius, y: p.y - a.radius, width: a.radius * 2, height: a.radius * 2)
        case .checklist: return CGRect(x: p.x, y: p.y, width: CGFloat((a.items.map(\.count).max() ?? 10) * 12 + 50), height: CGFloat(a.items.count) * 38 + 8)
        }
    }
}

final class HoverState: ObservableObject {
    @Published var id: Int?
    @Published var origin = CGPoint.zero   // top-left of the display the canvas covers, in global points (drawings use global points)
}

struct AnnotationCanvas: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var hover: HoverState
    let accent = Color(red: 0.25, green: 0.78, blue: 1.0)

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(model.annotations) { a in
                ZStack(alignment: .topLeading) {
                    shape(for: a)
                    if hover.id == a.id {
                        let b = AnnotationController.bounds(a)
                        Button { model.remove(a) } label: {
                            Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Color(white: 0.3))
                                .frame(width: 19, height: 19).background(Circle().fill(Color(white: 0.85).opacity(0.92)))
                                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                        .position(x: b.minX - 4, y: b.minY - 4)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel("Remove drawing")
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            if let c = model.cursor { AgentCursor(warp: c, moving: model.cursorMoving, pressed: model.cursorPress) }
        }
        .offset(x: -hover.origin.x, y: -hover.origin.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .onChange(of: model.annotations.map(\.id)) { _, _ in AnnotationController.shared.drawingsChanged(model.annotations) }
    }

    @ViewBuilder func shape(for a: Annotation) -> some View {
        let p = a.points.first ?? .zero
        switch a.kind {
        case .label:
            Text(a.text)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(model.textColor)
                .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                .padding(.horizontal, model.labelBackground == .clear ? 0 : 10).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 8).fill(model.labelBackground))
                .fixedSize()
                .offset(x: p.x, y: p.y)
        case .arrow:
            HandArrow(from: p, to: a.points.count > 1 ? a.points[1] : p).stroke(accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                .drawIn()
        case .circle:
            ZStack {
                Ellipse().stroke(accent, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    .frame(width: a.radius * 2.1, height: a.radius * 1.9).rotationEffect(.degrees(-6))
                Ellipse().stroke(accent.opacity(0.5), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    .frame(width: a.radius * 1.95, height: a.radius * 2.05).rotationEffect(.degrees(8))
            }
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            .position(x: p.x, y: p.y)
        case .checklist:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(a.items.enumerated()), id: \.offset) { i, item in
                    HStack(spacing: 10) {
                        Image(systemName: a.checked.contains(i) ? "checkmark" : "circle")
                            .font(.system(size: a.checked.contains(i) ? 19 : 13, weight: a.checked.contains(i) ? .semibold : .regular))
                            .foregroundStyle(a.checked.contains(i) ? Color(red: 0.2, green: 0.85, blue: 0.4) : model.textColor.opacity(0.7))
                            .frame(width: 26)
                            .contentTransition(.symbolEffect(.replace))
                        Text(item).font(.system(size: 20, weight: .regular)).foregroundStyle(model.textColor)
                            .strikethrough(false)
                    }
                    .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                }
            }
            .padding(model.labelBackground == .clear ? 0 : 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(model.labelBackground))
            .fixedSize()
            .offset(x: p.x, y: p.y)
        }
    }
}

/// A slightly curved, hand-drawn-looking arrow.
struct HandArrow: Shape {
    var from: CGPoint, to: CGPoint
    func path(in _: CGRect) -> Path {
        var p = Path()
        let dx = to.x - from.x, dy = to.y - from.y
        let len = max(1, hypot(dx, dy))
        // Hand-drawn S: leaves horizontally, bends, then arrives flat, like a quick pen stroke.
        let c1 = CGPoint(x: from.x + dx * 0.45, y: from.y + dy * 0.05)
        let c2 = CGPoint(x: from.x + dx * 0.35, y: to.y - dy * 0.02)
        p.move(to: from)
        p.addCurve(to: to, control1: c1, control2: c2)
        let angle = atan2(to.y - c2.y, to.x - c2.x)
        let head = min(12, len * 0.25)
        for s in [-1.0, 1.0] {
            p.move(to: to)
            p.addLine(to: CGPoint(x: to.x - head * cos(angle + s * 0.5), y: to.y - head * sin(angle + s * 0.5)))
        }
        return p
    }
}

extension View {
    /// Strokes animate in as if drawn.
    func drawIn() -> some View { modifier(DrawIn()) }
}

struct DrawIn: ViewModifier {
    @State private var shown = false
    func body(content: Content) -> some View {
        content.mask(Rectangle().scaleEffect(x: shown ? 1 : 0, anchor: .leading)).onAppear { withAnimation(.easeOut(duration: 0.35)) { shown = true } }
    }
}

/// Daedalus's own pointer: a rounded black triangle with a white edge that warps to where it goes (`CursorWarp`); a ring on clicks.
/// Drawn in the canvas's own points. It redraws every frame only while it moves.
struct AgentCursor: View {
    var warp: CursorWarp
    var moving = false
    var pressed = false
    var at: Date? = nil   // a fixed moment, for pictures of it

    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle().stroke(.white, lineWidth: 2).overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 0.5))
                .frame(width: 30, height: 30)
                .scaleEffect(pressed ? 1.3 : 0.6).opacity(pressed ? 0.9 : 0)
                .animation(.easeOut(duration: 0.25), value: pressed)
                .offset(x: warp.target.x - 15, y: warp.target.y - 15)
            TimelineView(.animation(paused: !moving)) { _ in
                let now = at ?? Date(), p = warp.corners(at: now), r = warp.radii(at: now)
                ZStack {
                    CornersShape(points: p, radii: r.map { $0 + 1.4 }).fill(.white).shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
                    CornersShape(points: p, radii: r).fill(.black)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// `--render-cursor <out.png>`: the warp in eight directions (rows: moments of it), to look at without running a task.
    @MainActor static func writePNG(_ path: String) -> Bool {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let sheet = ZStack(alignment: .topLeading) {
            Color(white: 0.8)
            ForEach(0..<48, id: \.self) { i in
                let a = Double(i % 8) * .pi / 4, c = CGPoint(x: CGFloat(i % 8) * 170 + 80, y: CGFloat(i / 8) * 170 + 80)
                let w: CursorWarp = { var w = CursorWarp(at: CGPoint(x: c.x - cos(a) * 200, y: c.y - sin(a) * 200)); w.move(to: c, now: t0); return w }()
                AgentCursor(warp: w, at: t0.addingTimeInterval([0.03, 0.045, 0.06, 0.08, 0.1, 0.15][i / 8]))
            }
        }.frame(width: 1360, height: 1020)
        let r = ImageRenderer(content: sheet); r.scale = 1.5
        guard let img = r.cgImage, let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}

/// A polygon with a dot of its own size at each corner, and edges that run smoothly from one dot to the next.
struct CornersShape: Shape {
    var points: [CGPoint], radii: [Double]
    func path(in _: CGRect) -> Path {
        var all = Path { $0.addLines(points); $0.closeSubpath() }.cgPath
        for i in points.indices {
            let j = (i + 1) % points.count, a = points[i], b = points[j], ra = radii[i], rb = radii[j]
            all = all.union(CGPath(ellipseIn: CGRect(x: a.x - ra, y: a.y - ra, width: ra * 2, height: ra * 2), transform: nil))
            let d = hypot(b.x - a.x, b.y - a.y)
            guard d > abs(ra - rb) + 0.01 else { continue }   // one dot is inside the other
            // The two lines that touch both dots.
            let along = atan2(b.y - a.y, b.x - a.x), lean = acos((ra - rb) / d)
            let edge = CGMutablePath()
            edge.addLines(between: [(a, ra, along + lean), (b, rb, along + lean), (b, rb, along - lean), (a, ra, along - lean)]
                .map { CGPoint(x: $0.0.x + cos($0.2) * $0.1, y: $0.0.y + sin($0.2) * $0.1) })
            edge.closeSubpath()
            all = all.union(edge)
        }
        return Path(all)
    }
}

/// Hides the Mac's own arrow, which is always drawn above every window, while `AgentCursor` stands in for it. macOS lets only the app in
/// front do that unless its connection to the window server says otherwise (looked up by name: without it, both show). It comes
/// back by itself if Daedalus quits.
@MainActor enum MacArrow {
    private static var hidden = false
    private static let allowed: Bool = {
        typealias Main = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        guard let lib = dlopen(nil, RTLD_NOW), let main = dlsym(lib, "CGSMainConnectionID"), let set = dlsym(lib, "CGSSetConnectionProperty") else { return false }
        let c = unsafeBitCast(main, to: Main.self)()
        return unsafeBitCast(set, to: SetProperty.self)(c, c, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()
    static func hide(_ on: Bool) {
        guard on != hidden, !on || allowed else { return }   // macOS counts hides and shows: they must pair up
        hidden = on
        if on { CGDisplayHideCursor(CGMainDisplayID()) } else { CGDisplayShowCursor(CGMainDisplayID()) }
    }
    /// macOS shows it again when Daedalus stops being the active app, as it does right after a request. A pair, so the count stays right.
    static func keepHidden() {
        guard hidden else { return }
        CGDisplayShowCursor(CGMainDisplayID()); CGDisplayHideCursor(CGMainDisplayID())
    }
}
