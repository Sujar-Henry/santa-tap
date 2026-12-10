// Santa Tap
// Double-tap the notch on a MacBook and it snows, then Santa flies across the screen.
//
//   santa-tap                     wait in the menu bar for a double tap
//   santa-tap --single            one tap is enough
//   santa-tap --demo              play the show once and exit
//   santa-tap --replay file.csv   run a tap-recorder recording through the detector

import AppKit
import IOKit
import IOKit.hid
import QuartzCore
import ServiceManagement
import SwiftUI

let args = CommandLine.arguments
var singleTapMode = args.contains("--single") || UserDefaults.standard.bool(forKey: "singleTap")
let demoMode = args.contains("--demo")

// MARK: - Tap detection
//
// Only rotation around the hinge line (gyro x) is used. Tapping the notch pushes the lid
// back, so the first jolt is negative and the lid then springs back at least as far the
// other way. Trackpad presses, clicks, typing and knocks on the desk push the base down,
// so their first jolt is positive. The numbers below came from recordings made with
// tools/tap-recorder on a MacBook Pro (M5 Pro); see the README for how to redo them.

final class TapDetector {
    var onTap: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var quietLog = false

    private let onsetLevel = 0.6         // a jolt starts when hinge rotation passes this
    private let quietLevel = 0.5         // ...after staying under this
    private let quietSamples = 12        // ...for this many samples (about 15 ms)
    private let windowSamples = 20       // samples examined after the start (about 25 ms)
    private let minFirstJolt = 1.0       // size of the first, negative jolt
    private let minRebound = 0.7         // spring-back, as a fraction of the first jolt
    private let refractory = 0.12        // seconds to let the lid stop ringing
    private let doubleTapGap = 0.12...0.75

    private var base = 0.0
    private var haveBase = false
    private var quiet = 0
    private var window: [Double] = []    // non-empty while examining a jolt
    private var onsetTime = 0.0
    private var busyUntil = -10.0
    private var lastTap = -10.0

    func feed(t: Double, x: Double) {
        if !haveBase { base = x; haveBase = true; return }
        let d = x - base
        base += 0.01 * d
        defer { quiet = abs(d) < quietLevel ? quiet + 1 : 0 }

        if !window.isEmpty {
            window.append(d)
            if window.count >= windowSamples { classify(); window = [] }
            return
        }
        guard t >= busyUntil, quiet >= quietSamples, abs(d) > onsetLevel else { return }
        busyUntil = t + refractory
        if d < 0 { onsetTime = t; window = [d] }      // a positive first jolt is never a notch tap
    }

    /// Seconds since the last click or key press anywhere on the system. Needs no permission.
    static func secondsSinceInput() -> Double {
        let kinds: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                    .otherMouseDown, .otherMouseUp, .keyDown, .keyUp]
        return kinds.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 1e9
    }

    private func classify() {
        var k = 0                                      // bottom of the first jolt
        while k + 1 < window.count, window[k + 1] < window[k] { k += 1 }
        let first = window[k]
        let rebound = window[k..<min(k + 9, window.count)].max() ?? 0
        let shaped = first <= -minFirstJolt && rebound >= minRebound * abs(first)
        // A click or key press right next to the jolt means a hand was on the trackpad or keyboard.
        let fromInput = shaped && !quietLog && TapDetector.secondsSinceInput() < 0.35
        let isTap = shaped && !fromInput
        if !quietLog {
            print(String(format: "jolt  first=%+.2f  spring-back=%+.2f  %@", first, rebound,
                         isTap ? "TAP" : fromInput ? "ignored (click or key)" : "ignored"))
        }
        guard isTap else { return }
        if singleTapMode { onDoubleTap?(); return }
        if doubleTapGap.contains(onsetTime - lastTap) {
            lastTap = -10
            onDoubleTap?()
        } else {
            lastTap = onsetTime
            onTap?()
        }
    }
}

// MARK: - Gyroscope

final class Gyro {
    private var manager: IOHIDManager?
    private var devices: [IOHIDDevice] = []
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    var onSample: ((Double, Double, Double, Double) -> Void)?

    func start() -> Bool {
        // The sensors idle until asked to report.
        var iter: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &iter)
        while case let s = IOIteratorNext(iter), s != 0 {
            IORegistryEntrySetCFProperty(s, "SensorPropertyReportingState" as CFString, 1 as CFNumber)
            IORegistryEntrySetCFProperty(s, "SensorPropertyPowerState" as CFString, 1 as CFNumber)
            IORegistryEntrySetCFProperty(s, "ReportInterval" as CFString, 1000 as CFNumber)
            IOObjectRelease(s)
        }
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        manager = mgr
        IOHIDManagerSetDeviceMatching(mgr, [kIOHIDPrimaryUsagePageKey: 0xFF00,
                                            kIOHIDPrimaryUsageKey: 9] as CFDictionary)
        guard IOHIDManagerOpen(mgr, 0) == kIOReturnSuccess else { return false }
        for d in (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? [] {
            let size = IOHIDDeviceGetProperty(d, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 0
            guard size == 22, IOHIDDeviceOpen(d, 0) == kIOReturnSuccess else { continue }
            devices.append(d)
            IOHIDDeviceRegisterInputReportCallback(d, buf, 64, { ctx, _, _, _, _, report, len in
                guard len >= 18, let ctx else { return }
                let me = Unmanaged<Gyro>.fromOpaque(ctx).takeUnretainedValue()
                func v(_ o: Int) -> Double {
                    Double(UnsafeRawPointer(report).loadUnaligned(fromByteOffset: o, as: Int32.self)) / 65536.0
                }
                me.onSample?(CACurrentMediaTime(), v(6), v(10), v(14))
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        }
        return !devices.isEmpty
    }
}

// MARK: - Drawing the sleigh and Santa (faces right; the reindeer are separate jointed rigs)

let spriteSize = NSSize(width: 160, height: 135)

func drawSleigh() {
    let red = NSColor(calibratedRed: 0.82, green: 0.08, blue: 0.10, alpha: 1)
    let darkRed = NSColor(calibratedRed: 0.55, green: 0.04, blue: 0.07, alpha: 1)
    let gold = NSColor(calibratedRed: 1.0, green: 0.80, blue: 0.25, alpha: 1)
    let skin = NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.68, alpha: 1)

    func line(_ a: NSPoint, _ b: NSPoint, _ w: CGFloat, _ c: NSColor) {
        let p = NSBezierPath(); p.move(to: a); p.line(to: b)
        p.lineWidth = w; p.lineCapStyle = .round; c.setStroke(); p.stroke()
    }
    func oval(_ r: NSRect, _ c: NSColor) { c.setFill(); NSBezierPath(ovalIn: r).fill() }
    func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ c: NSColor) {
        oval(NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2), c)
    }

    // Sack of presents
    dot(30, 74, 22, NSColor(calibratedRed: 0.45, green: 0.30, blue: 0.16, alpha: 1))
    line(NSPoint(x: 22, y: 93), NSPoint(x: 38, y: 93), 3, gold)

    // Santa
    oval(NSRect(x: 58, y: 46, width: 42, height: 48), red)                             // coat
    line(NSPoint(x: 84, y: 80), NSPoint(x: 102, y: 78), 9, red)                        // arm
    dot(103, 78, 5, NSColor(calibratedWhite: 0.97, alpha: 1))                          // cuff
    dot(80, 100, 11, skin)                                                             // face
    oval(NSRect(x: 72, y: 82, width: 22, height: 17), .white)                          // beard
    dot(85, 102, 1.4, .black)                                                          // eye
    let hat = NSBezierPath()
    hat.move(to: NSPoint(x: 69, y: 106)); hat.line(to: NSPoint(x: 92, y: 106))
    hat.curve(to: NSPoint(x: 60, y: 122), controlPoint1: NSPoint(x: 86, y: 128), controlPoint2: NSPoint(x: 70, y: 130))
    hat.close(); red.setFill(); hat.fill()
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 67, y: 103, width: 27, height: 7), xRadius: 3.5, yRadius: 3.5).fill()
    dot(60, 121, 5.5, .white)                                                          // pom-pom

    // Sleigh body
    let body = NSBezierPath()
    body.move(to: NSPoint(x: 8, y: 32))
    body.line(to: NSPoint(x: 128, y: 32))
    body.curve(to: NSPoint(x: 138, y: 74), controlPoint1: NSPoint(x: 144, y: 36), controlPoint2: NSPoint(x: 148, y: 62))
    body.curve(to: NSPoint(x: 108, y: 54), controlPoint1: NSPoint(x: 128, y: 70), controlPoint2: NSPoint(x: 118, y: 54))
    body.line(to: NSPoint(x: 42, y: 54))
    body.curve(to: NSPoint(x: 5, y: 88), controlPoint1: NSPoint(x: 24, y: 54), controlPoint2: NSPoint(x: 12, y: 72))
    body.curve(to: NSPoint(x: 8, y: 32), controlPoint1: NSPoint(x: -4, y: 70), controlPoint2: NSPoint(x: -2, y: 42))
    body.close()
    red.setFill(); body.fill()
    body.lineWidth = 2.5; gold.setStroke(); body.stroke()
    line(NSPoint(x: 22, y: 42), NSPoint(x: 122, y: 42), 3, darkRed)

    // Runner
    line(NSPoint(x: 38, y: 16), NSPoint(x: 38, y: 32), 3, gold)
    line(NSPoint(x: 104, y: 16), NSPoint(x: 104, y: 32), 3, gold)
    let runner = NSBezierPath()
    runner.move(to: NSPoint(x: 6, y: 20))
    runner.curve(to: NSPoint(x: 22, y: 14), controlPoint1: NSPoint(x: 8, y: 15), controlPoint2: NSPoint(x: 14, y: 14))
    runner.line(to: NSPoint(x: 128, y: 14))
    runner.curve(to: NSPoint(x: 150, y: 40), controlPoint1: NSPoint(x: 148, y: 14), controlPoint2: NSPoint(x: 156, y: 28))
    runner.lineWidth = 4; runner.lineCapStyle = .round; gold.setStroke(); runner.stroke()
}

func makeSleighImage() -> NSImage {
    NSImage(size: spriteSize, flipped: false) { _ in drawSleigh(); return true }
}

func makeFlakeImage() -> CGImage {
    let n = 48
    let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let colours = [CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                   CGColor(red: 1, green: 1, blue: 1, alpha: 0.85),
                   CGColor(red: 1, green: 1, blue: 1, alpha: 0)] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colours, locations: [0, 0.45, 1])!
    let c = CGPoint(x: n / 2, y: n / 2)
    ctx.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(n / 2), options: [])
    return ctx.makeImage()!
}

// MARK: - Jointed rig
//
// Santa's team is a train of separate pieces (three reindeer, then the sleigh). Each piece sits
// at its own point on the flight path and turns to face along it, so the team bends through the
// loop. Each reindeer has hip and knee joints on all four legs and a neck joint.

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: a) }
let furColour = rgb(0.55, 0.36, 0.20), darkFurColour = rgb(0.36, 0.22, 0.12)
let hoofColour = rgb(0.15, 0.10, 0.07), goldColour = rgb(1.0, 0.80, 0.25), redColour = rgb(0.82, 0.08, 0.10)

func shapeLine(_ a: CGPoint, _ b: CGPoint, _ width: CGFloat, _ colour: CGColor) -> CAShapeLayer {
    let l = CAShapeLayer()
    let p = CGMutablePath(); p.move(to: a); p.addLine(to: b)
    l.path = p; l.strokeColor = colour; l.lineWidth = width; l.lineCap = .round; l.fillColor = nil
    return l
}
func shapeOval(_ r: CGRect, _ colour: CGColor) -> CAShapeLayer {
    let l = CAShapeLayer()
    l.path = CGPath(ellipseIn: r, transform: nil); l.fillColor = colour
    return l
}
func shapeDot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ colour: CGColor) -> CAShapeLayer {
    shapeOval(CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2), colour)
}

/// One piece of the train. Local coordinates: x forward, y up, origin at the piece's centre.
class Piece {
    let holder = CALayer()       // placed and turned along the path
    let flip = CALayer()         // the art faces right but flies left; this keeps it upright
    let content = CALayer()      // what bobs
    let offset: CGFloat          // how far behind the lead reindeer, in sprite points
    private var pos = CGPoint.zero, angle: CGFloat = 0, scale: CGFloat = 1

    init(offset: CGFloat) {
        self.offset = offset
        flip.transform = CATransform3DMakeScale(1, -1, 1)
        flip.shadowColor = rgb(1, 1, 1)
        flip.shadowOpacity = 0.85
        flip.shadowRadius = 8
        flip.shadowOffset = .zero
        holder.addSublayer(flip)
        flip.addSublayer(content)
    }

    func place(at p: CGPoint, angle a: CGFloat, scale k: CGFloat) {
        pos = p; angle = a; scale = k
        holder.position = p
        holder.setAffineTransform(CGAffineTransform(rotationAngle: a).scaledBy(x: k, y: k))
    }

    /// Where a local point currently is on screen (used to attach the reins).
    func onScreen(_ local: CGPoint) -> CGPoint {
        let x = local.x * scale, y = -local.y * scale
        return CGPoint(x: pos.x + x * cos(angle) - y * sin(angle), y: pos.y + x * sin(angle) + y * cos(angle))
    }

    func animate(_ t: Double) {}
}

final class Leg {
    let hip = CALayer(), knee = CALayer()
    init(at p: CGPoint, colour: CGColor) {
        hip.position = p
        hip.addSublayer(shapeLine(.zero, CGPoint(x: 0, y: -18), 5.5, colour))
        knee.position = CGPoint(x: 0, y: -18)
        knee.addSublayer(shapeLine(.zero, CGPoint(x: 0, y: -16), 4.5, colour))
        knee.addSublayer(shapeDot(0, -17, 2.8, hoofColour))
        hip.addSublayer(knee)
    }
    func pose(hip h: Double, knee k: Double) {
        hip.setAffineTransform(CGAffineTransform(rotationAngle: h))
        knee.setAffineTransform(CGAffineTransform(rotationAngle: k))
    }
}

final class Reindeer: Piece {
    static let harness = CGPoint(x: 7, y: 12)        // where the reins attach
    private let farBack = Leg(at: CGPoint(x: -14, y: -5), colour: darkFurColour)
    private let farFront = Leg(at: CGPoint(x: 20, y: -5), colour: darkFurColour)
    private let nearBack = Leg(at: CGPoint(x: -19, y: -5), colour: furColour)
    private let nearFront = Leg(at: CGPoint(x: 15, y: -5), colour: furColour)
    private let head = CALayer()
    private let tail = CALayer()
    private let phase: Double

    init(offset: CGFloat, lead: Bool, phase: Double) {
        self.phase = phase
        super.init(offset: offset)
        content.addSublayer(farBack.hip)
        content.addSublayer(farFront.hip)

        tail.position = CGPoint(x: -29, y: 5)
        tail.addSublayer(shapeLine(.zero, CGPoint(x: -6, y: 3), 7, rgb(0.95, 0.95, 0.95)))
        content.addSublayer(tail)

        content.addSublayer(shapeOval(CGRect(x: -31, y: -12, width: 62, height: 25), furColour))

        head.position = CGPoint(x: 23, y: 4)             // neck joint
        for (a, b) in [((16, 34), (9, 54)), ((13, 43), (3, 49)), ((21, 34), (27, 54)), ((24, 44), (34, 49))] {
            head.addSublayer(shapeLine(CGPoint(x: a.0, y: a.1), CGPoint(x: b.0, y: b.1), 2.6, darkFurColour))
        }
        head.addSublayer(shapeLine(.zero, CGPoint(x: 17, y: 24), 12, furColour))
        head.addSublayer(shapeOval(CGRect(x: 9, y: 20, width: 27, height: 16), furColour))
        head.addSublayer(shapeDot(25, 30, 1.6, rgb(0, 0, 0)))
        if lead {
            head.addSublayer(shapeDot(36, 26, 7, rgb(1, 0.2, 0.15, 0.35)))
            head.addSublayer(shapeDot(36, 26, 4, rgb(1, 0.12, 0.10)))
        } else {
            head.addSublayer(shapeDot(36, 26, 3, rgb(0, 0, 0)))
        }
        content.addSublayer(head)

        content.addSublayer(shapeLine(CGPoint(x: 7, y: -11), CGPoint(x: 7, y: 12), 3.5, redColour))
        content.addSublayer(shapeDot(7, -11, 3, goldColour))
        content.addSublayer(nearBack.hip)
        content.addSublayer(nearFront.hip)
    }

    /// Gallop: front and back legs reach apart, then gather under the body.
    override func animate(_ t: Double) {
        func pose(_ p: Double) -> (fh: Double, fk: Double, bh: Double, bk: Double) {
            (0.15 + 0.75 * sin(p), -(0.55 + 0.55 * sin(p - 1.3)),
             -0.10 - 0.70 * sin(p - 0.4), -(0.35 + 0.35 * sin(p + 0.5)))
        }
        let p = 2 * Double.pi * 2.3 * t + phase
        let near = pose(p), far = pose(p + 0.6)
        nearFront.pose(hip: near.fh, knee: near.fk)
        nearBack.pose(hip: near.bh, knee: near.bk)
        farFront.pose(hip: far.fh, knee: far.fk)
        farBack.pose(hip: far.bh, knee: far.bk)
        head.setAffineTransform(CGAffineTransform(rotationAngle: 0.10 * sin(p + 0.8)))
        tail.setAffineTransform(CGAffineTransform(rotationAngle: 0.5 * sin(p * 2)))
        content.position = CGPoint(x: 0, y: 3 * sin(p - 0.5))
        content.setAffineTransform(CGAffineTransform(rotationAngle: 0.06 * sin(p + 1.2)))
    }
}

final class SleighPiece: Piece {
    static let hand = CGPoint(x: 28, y: 28)          // Santa's hand, where the reins start
    init(offset: CGFloat, image: NSImage, contentsScale: CGFloat) {
        super.init(offset: offset)
        let art = CALayer()
        art.bounds = CGRect(origin: .zero, size: spriteSize)
        art.anchorPoint = CGPoint(x: 75 / spriteSize.width, y: 50 / spriteSize.height)
        art.position = .zero
        art.contents = image
        art.contentsScale = contentsScale
        content.addSublayer(art)
    }
    override func animate(_ t: Double) {             // the sleigh sways on its reins
        content.setAffineTransform(CGAffineTransform(rotationAngle: 0.05 * sin(2 * Double.pi * 0.9 * t)))
        content.position = CGPoint(x: 0, y: 2 * sin(2 * Double.pi * 1.3 * t))
    }
}

/// The route: in from the top right, one loop in the middle, out through the bottom left.
struct FlightPath {
    private var pts: [CGPoint] = []
    private var cum: [CGFloat] = [0]
    var length: CGFloat { cum[cum.count - 1] }

    init(width w: CGFloat, height h: CGFloat, scale k: CGFloat) {
        let r = h * 0.21
        let centre = CGPoint(x: w * 0.5, y: h * 0.52)
        let bottom = CGPoint(x: centre.x, y: centre.y - r)
        func cubic(_ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint) {
            for i in 0...200 {
                let t = CGFloat(i) / 200, u = 1 - t
                pts.append(CGPoint(x: u*u*u*a.x + 3*u*u*t*c1.x + 3*u*t*t*c2.x + t*t*t*b.x,
                                   y: u*u*u*a.y + 3*u*u*t*c1.y + 3*u*t*t*c2.y + t*t*t*b.y))
            }
        }
        cubic(CGPoint(x: w + 120 * k, y: h * 0.90), CGPoint(x: w * 0.86, y: h * 0.80),
              CGPoint(x: centre.x + w * 0.24, y: bottom.y), bottom)
        for i in 1...300 {                            // the loop: up the left side, over the top
            let a = -CGFloat.pi / 2 - 2 * .pi * CGFloat(i) / 300
            pts.append(CGPoint(x: centre.x + r * cos(a), y: centre.y + r * sin(a)))
        }
        cubic(bottom, CGPoint(x: centre.x - w * 0.24, y: bottom.y),
              CGPoint(x: w * 0.14, y: h * 0.16), CGPoint(x: -120 * k, y: h * 0.06))
        for i in 1..<pts.count {
            cum.append(cum[i - 1] + hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y))
        }
    }

    /// Point at a distance along the route; carries on in a straight line before the start and past the end.
    func point(_ s: CGFloat) -> CGPoint {
        func extend(from a: CGPoint, towards b: CGPoint, by d: CGFloat) -> CGPoint {
            let len = max(hypot(b.x - a.x, b.y - a.y), 0.0001)
            return CGPoint(x: a.x + (b.x - a.x) / len * d, y: a.y + (b.y - a.y) / len * d)
        }
        let n = pts.count
        if s <= 0 { return extend(from: pts[0], towards: pts[1], by: s) }
        if s >= length { return extend(from: pts[n - 1], towards: pts[n - 2], by: -(s - length)) }
        var lo = 0, hi = n - 1
        while hi - lo > 1 { let mid = (lo + hi) / 2; if cum[mid] <= s { lo = mid } else { hi = mid } }
        let f = (s - cum[lo]) / max(cum[hi] - cum[lo], 0.0001)
        return CGPoint(x: pts[lo].x + (pts[hi].x - pts[lo].x) * f, y: pts[lo].y + (pts[hi].y - pts[lo].y) * f)
    }

    func angle(_ s: CGFloat) -> CGFloat {
        let a = point(s - 6), b = point(s + 6)
        return atan2(b.y - a.y, b.x - a.x)
    }
}

// MARK: - The show

final class Show: NSObject {
    let window: NSWindow
    let root: CALayer
    let size: NSSize
    private let flake = makeFlakeImage()
    private let sleigh = makeSleighImage()
    private(set) var running = false
    private var hideWork: DispatchWorkItem?
    // the flight in progress
    private var link: CADisplayLink?
    private var pieces: [Piece] = []
    private var reins: CAShapeLayer?
    private var route: FlightPath?
    private var flightStart = 0.0
    private var flightScale: CGFloat = 1
    var onFinished: (() -> Void)?

    init(screen: NSScreen) {
        size = screen.frame.size
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true           // clicks pass straight through to your apps
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        root = view.layer!
        super.init()
    }

    private func showWindow(hideAfter seconds: Double) {
        hideWork?.cancel()
        window.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.running else { return }
            self.window.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Gold ring(s) from the notch, so you can see a tap registered.
    func ripple(big: Bool) {
        if !running { showWindow(hideAfter: 1.2) }
        let gold = CGColor(red: 1, green: 0.85, blue: 0.3, alpha: 1)
        let top = CGPoint(x: size.width / 2, y: size.height)
        for i in 0..<(big ? 3 : 1) {
            let ring = CAShapeLayer()
            let r: CGFloat = 50
            ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
            ring.position = top
            ring.fillColor = nil
            ring.strokeColor = gold
            ring.lineWidth = big ? 5 : 3
            ring.opacity = 0
            root.addSublayer(ring)
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 1; scale.toValue = big ? 12 - Double(i) * 3 : 4
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.95; fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = big ? 0.9 : 0.5
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(group, forKey: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + group.duration) { ring.removeFromSuperlayer() }
        }
        if big {
            let flash = CALayer()
            flash.frame = CGRect(x: 0, y: size.height - 8, width: size.width, height: 8)
            flash.backgroundColor = gold
            flash.opacity = 0
            root.addSublayer(flash)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.9; fade.toValue = 0; fade.duration = 0.7
            flash.add(fade, forKey: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { flash.removeFromSuperlayer() }
        }
    }

    func play() {
        guard !running else { return }
        running = true
        hideWork?.cancel()
        window.orderFrontRegardless()
        ripple(big: true)

        let snowSeconds = 20.0
        let fallSeconds = 14.0
        let snow = makeSnow(lifetime: Float(fallSeconds))
        root.addSublayer(snow)

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in self?.flySanta() }
        DispatchQueue.main.asyncAfter(deadline: .now() + snowSeconds) { snow.birthRate = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + snowSeconds + fallSeconds) { [weak self] in
            snow.removeFromSuperlayer()
            guard let self else { return }
            self.running = false
            self.window.orderOut(nil)
            self.onFinished?()
        }
    }

    private func makeSnow(lifetime: Float) -> CAEmitterLayer {
        let e = CAEmitterLayer()
        e.frame = root.bounds
        e.emitterShape = .line
        e.emitterPosition = CGPoint(x: size.width / 2, y: size.height + 20)
        e.emitterSize = CGSize(width: size.width * 1.5, height: 1)
        e.beginTime = CACurrentMediaTime()
        func cell(rate: Float, scale: CGFloat, speed: CGFloat, alpha: Float) -> CAEmitterCell {
            let c = CAEmitterCell()
            c.contents = flake
            c.birthRate = rate
            c.lifetime = lifetime
            c.velocity = speed
            c.velocityRange = speed * 0.3
            c.emissionLongitude = -.pi / 2          // straight down
            c.emissionRange = .pi / 6            // spreads evenly to both sides
            c.yAcceleration = -6
            c.scale = scale
            c.scaleRange = scale * 0.5
            c.alphaRange = 0.25
            c.color = CGColor(red: 1, green: 1, blue: 1, alpha: CGFloat(alpha))
            return c
        }
        e.emitterCells = [
            cell(rate: 130, scale: 0.10, speed: 95, alpha: 0.75),     // far, small, slow
            cell(rate: 65, scale: 0.19, speed: 135, alpha: 0.9),
            cell(rate: 18, scale: 0.34, speed: 185, alpha: 0.95),     // near, big, fast
        ]
        return e
    }

    private func flySanta() {
        let k = size.width / 1512                                   // the team scales with the screen
        flightScale = k
        route = FlightPath(width: size.width, height: size.height, scale: k)
        pieces = [
            Reindeer(offset: 0, lead: true, phase: 0),
            Reindeer(offset: 100, lead: false, phase: 1.1),
            Reindeer(offset: 200, lead: false, phase: 2.3),
            SleighPiece(offset: 356, image: sleigh, contentsScale: window.backingScaleFactor),
        ]
        let line = CAShapeLayer()
        line.strokeColor = goldColour
        line.fillColor = nil
        line.lineWidth = 1.8 * k
        line.lineJoin = .round
        root.addSublayer(line)
        reins = line
        for p in pieces.reversed() { root.addSublayer(p.holder) }   // sleigh at the back, lead on top

        flightStart = CACurrentMediaTime()
        tick()
        let l = window.contentView!.displayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// Runs every screen refresh while Santa is in the air.
    @objc private func tick() {
        guard let route else { return }
        let k = flightScale
        let t = CACurrentMediaTime() - flightStart
        let speed = route.length / 8                                // points per second
        let lead = CGFloat(t) * speed

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for p in pieces {
            let s = lead - p.offset * k
            p.place(at: route.point(s), angle: route.angle(s), scale: k)
            p.animate(t)
        }
        // Reins: Santa's hand, then each harness up to the lead reindeer.
        let path = CGMutablePath()
        path.move(to: pieces[3].onScreen(SleighPiece.hand))
        for i in [2, 1, 0] { path.addLine(to: pieces[i].onScreen(Reindeer.harness)) }
        reins?.path = path
        CATransaction.commit()

        if lead - pieces[3].offset * k > route.length + 200 * k {   // sleigh is off the screen
            link?.invalidate(); link = nil
            for p in pieces { p.holder.removeFromSuperlayer() }
            reins?.removeFromSuperlayer()
            pieces = []; reins = nil; self.route = nil
        }
    }
}

// MARK: - Setup window
//
// A three-step walkthrough: what this is, a place to try the tap with feedback, and settings.
// It opens on first launch and from the menu bar.

final class GuideModel: ObservableObject {
    @Published var step = 0
    @Published var tapsLit = 0                 // dots lit on the "try it" step
    @Published var succeeded = false
    @Published var singleTap = singleTapMode {
        didSet {
            singleTapMode = singleTap
            UserDefaults.standard.set(singleTap, forKey: "singleTap")
            tapsLit = 0; succeeded = false
            onTriggerChanged?()
        }
    }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    var sensorFound = true
    let isAppBundle = Bundle.main.bundlePath.hasSuffix(".app")
    var onPreview: (() -> Void)?
    var onDone: (() -> Void)?
    var onTriggerChanged: (() -> Void)?
    private var clearWork: DispatchWorkItem?

    /// Called for every accepted tap. `complete` means it finished the trigger.
    func tapSeen(complete: Bool) {
        clearWork?.cancel()
        if complete {
            tapsLit = singleTap ? 1 : 2
            succeeded = true
        } else {
            tapsLit = 1
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.succeeded else { return }
                self.tapsLit = 0
            }
            clearWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            print("Could not change the login item: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct GuideView: View {
    @ObservedObject var model: GuideModel
    let sleigh: NSImage
    private let gold = Color(red: 1.0, green: 0.80, blue: 0.25)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.09, blue: 0.22), Color(red: 0.13, green: 0.22, blue: 0.45)],
                               startPoint: .top, endPoint: .bottom)
                Image(nsImage: sleigh).resizable().scaledToFit().frame(height: 96)
                    .shadow(color: .white.opacity(0.6), radius: 8)
            }
            .frame(height: 140)

            Group {
                switch model.step {
                case 0: welcome
                case 1: tryIt
                default: settings
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            HStack {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { i in
                        Circle().fill(i == model.step ? Color.primary : Color.secondary.opacity(0.3))
                            .frame(width: 7, height: 7)
                    }
                }
                Spacer()
                if model.step > 0 { Button("Back") { model.step -= 1 } }
                if model.step < 2 {
                    Button("Continue") { model.step += 1 }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { model.onDone?() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 460, height: 470)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Santa Tap").font(.title2.bold())
            Text("Tap the notch at the top of your screen and it snows over whatever you're doing. A few seconds later Santa flies past.")
            Text("It listens to the motion sensor built into your MacBook. It doesn't use the camera or microphone, and nothing leaves your Mac.")
                .foregroundStyle(.secondary)
            Label(model.sensorFound ? "Motion sensor found" : "No motion sensor found on this Mac",
                  systemImage: model.sensorFound ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(model.sensorFound ? Color.green : Color.orange)
                .padding(.top, 4)
            if !model.sensorFound {
                Text("Tapping won't work here, but you can still start the show from the menu bar.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var tryIt: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Try it").font(.title2.bold())
            Text(model.singleTap
                 ? "Tap the top edge of the lid, right by the notch, with a fingertip."
                 : "Tap the top edge of the lid twice, right by the notch, about as fast as a double-click.")
            HStack(spacing: 14) {
                ForEach(0..<(model.singleTap ? 1 : 2), id: \.self) { i in
                    Circle()
                        .fill(i < model.tapsLit ? gold : Color.secondary.opacity(0.18))
                        .frame(width: 34, height: 34)
                        .overlay(Circle().stroke(gold.opacity(0.7), lineWidth: 2))
                }
                Text(model.succeeded ? "That's it. Here comes the snow." : model.tapsLit == 1 ? "One..." : "Waiting for a tap")
                    .foregroundStyle(model.succeeded ? Color.primary : Color.secondary)
            }
            .padding(.vertical, 6)
            .animation(.easeOut(duration: 0.15), value: model.tapsLit)
            Text("If nothing lights up, tap a little more firmly, and keep your other hand off the keyboard and trackpad. Taps that land together with a click or key press are ignored on purpose.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings").font(.title2.bold())
            VStack(alignment: .leading, spacing: 6) {
                Text("Start the show on a")
                Picker("", selection: $model.singleTap) {
                    Text("Double tap").tag(false)
                    Text("Single tap").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Text("Double tap is harder to set off by accident.").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Open Santa Tap when I log in", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    .disabled(!model.isAppBundle)
                if !model.isAppBundle {
                    Text("Available when running the app built with `make app`.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Button("Preview the show") { model.onPreview?() }
            Text("Santa Tap lives in the menu bar. Open this window again from there.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var show: Show!
    let gyro = Gyro()
    let detector = TapDetector()
    let guide = GuideModel()
    var statusItem: NSStatusItem!
    var hintItem: NSMenuItem!
    var guideWindow: NSWindow?

    func applicationDidFinishLaunching(_ note: Notification) {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        show = Show(screen: screen)

        if demoMode {
            show.onFinished = { exit(0) }
            show.play()
            return
        }

        detector.onTap = { [weak self] in
            self?.show.ripple(big: false)
            self?.guide.tapSeen(complete: false)
        }
        detector.onDoubleTap = { [weak self] in
            self?.show.play()
            self?.guide.tapSeen(complete: true)
        }
        gyro.onSample = { [weak self] t, x, _, _ in self?.detector.feed(t: t, x: x) }
        guide.sensorFound = gyro.start()
        if !guide.sensorFound { print("Could not open the gyroscope; tapping is disabled.") }

        guide.onPreview = { [weak self] in self?.show.play() }
        guide.onDone = { [weak self] in self?.guideWindow?.close() }
        guide.onTriggerChanged = { [weak self] in self?.updateHint() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🎅"
        let menu = NSMenu()
        hintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)
        menu.addItem(NSMenuItem(title: "Let it snow now", action: #selector(playNow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Setup and Settings…", action: #selector(openGuide), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Santa Tap", action: #selector(quit), keyEquivalent: "q"))
        for item in menu.items { item.target = self }
        statusItem.menu = menu
        updateHint()

        if !UserDefaults.standard.bool(forKey: "hasOnboarded") || !guide.sensorFound { openGuide() }
    }

    func updateHint() {
        hintItem.title = !guide.sensorFound ? "No motion sensor found"
            : singleTapMode ? "Tap the notch" : "Double-tap the notch"
    }

    @objc func openGuide() {
        if guideWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Santa Tap"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: GuideView(model: guide, sleigh: makeSleighImage()))
            w.center()
            guideWindow = w
        }
        // First time: start at the welcome step. After that, go straight to settings.
        guide.step = UserDefaults.standard.bool(forKey: "hasOnboarded") ? 2 : 0
        guide.tapsLit = 0
        guide.succeeded = false
        NSApp.activate(ignoringOtherApps: true)
        guideWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        UserDefaults.standard.set(true, forKey: "hasOnboarded")
    }

    @objc func playNow() { show.play() }
    @objc func quit() { NSApp.terminate(nil) }
}

setvbuf(stdout, nil, _IOLBF, 0)

if let i = args.firstIndex(of: "--replay"), i + 1 < args.count {
    // Feed a recording from tap-recorder through the detector and count taps per step.
    let detector = TapDetector()
    detector.quietLog = true
    singleTapMode = false
    var counts: [String: (taps: Int, doubles: Int)] = [:]
    var order: [String] = []
    var phase = ""
    detector.onTap = { counts[phase, default: (0, 0)].taps += 1 }
    detector.onDoubleTap = { counts[phase, default: (0, 0)].taps += 1; counts[phase, default: (0, 0)].doubles += 1 }
    let text = (try? String(contentsOfFile: args[i + 1], encoding: .utf8)) ?? ""
    for line in text.split(separator: "\n") {
        let f = line.split(separator: ",")
        guard f.count >= 6, f[1] == "gyro", let t = Double(f[0]), let x = Double(f[2]) else { continue }
        phase = String(f[5])
        if !order.contains(phase) { order.append(phase) }
        detector.feed(t: t, x: x)
    }
    for p in order {
        let c = counts[p] ?? (0, 0)
        print("\(p): \(c.taps) taps, of which \(c.doubles) completed a double tap")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
