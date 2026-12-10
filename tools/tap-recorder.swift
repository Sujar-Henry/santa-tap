// tap-recorder
// A guided one-minute recording of the accelerometer and gyroscope, for working out how a
// notch tap differs from everything else on a particular Mac. It shows a prompt for each
// step and flashes gold rings from the notch whenever it sees a jolt, using a deliberately
// crude detector so that every kind of jolt shows up.
//
//   tap-recorder [output.csv]     default output is tap-recording.csv
//
// Each row is: time, sensor, x, y, z, step. Feed the file to tools/analyze.py.

import AppKit
import IOKit
import IOKit.hid

// MARK: - Script the person follows

struct Phase { let seconds: Double; let key: String; let text: String }
let phases: [Phase] = [
    Phase(seconds: 4, key: "ready", text: "Get ready: hands off the laptop"),
    Phase(seconds: 4, key: "still", text: "Sit still. Don't touch anything"),
    Phase(seconds: 12, key: "notch", text: "Double-tap the notch 5 times: tap-tap, pause"),
    Phase(seconds: 10, key: "padtap", text: "Tap the trackpad 8 times, the way that sets it off"),
    Phase(seconds: 10, key: "padclick", text: "Click the trackpad firmly 8 times"),
    Phase(seconds: 7, key: "move", text: "Move the cursor around and scroll"),
    Phase(seconds: 7, key: "type", text: "Type a sentence on the keyboard"),
    Phase(seconds: 2, key: "done", text: "Done, thank you!"),
]
let totalSeconds = phases.reduce(0) { $0 + $1.seconds }

func phaseAt(_ t: Double) -> (phase: Phase, remaining: Double) {
    var end = 0.0
    for p in phases {
        end += p.seconds
        if t < end { return (p, end - t) }
    }
    return (phases[phases.count - 1], 0)
}

// MARK: - Shared state (everything runs on the main thread)

final class State {
    let start = CACurrentMediaTime()
    var lines: [String] = ["t,sensor,x,y,z,phase"]
    var events: [String] = []
    // live detector
    var base = (0.0, 0.0, 0.0)
    var haveBase = false
    var noise = 0.005
    var lastTrigger = -10.0
    var meter = 0.0          // decaying peak, for the bar
    var lastPeak = 0.0
    var tapCount = 0
    var ripples: [(t: Double, strength: Double)] = []
    var accelCount = 0
    var gyroCount = 0
    var now: Double { CACurrentMediaTime() - start }
}
let state = State()
state.lines.reserveCapacity(100_000)

// MARK: - Sensors

final class Sensor {
    let kind: String
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    init(_ kind: String) { self.kind = kind }
}
var sensors: [Sensor] = []
var hidManager: IOHIDManager?      // kept alive for the life of the app
var hidDevices: [IOHIDDevice] = []

func wakeSensors() {
    var iter: io_iterator_t = 0
    IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &iter)
    while case let s = IOIteratorNext(iter), s != 0 {
        IORegistryEntrySetCFProperty(s, "SensorPropertyReportingState" as CFString, 1 as CFNumber)
        IORegistryEntrySetCFProperty(s, "SensorPropertyPowerState" as CFString, 1 as CFNumber)
        IORegistryEntrySetCFProperty(s, "ReportInterval" as CFString, 1000 as CFNumber)
        IOObjectRelease(s)
    }
}

func handleSample(kind: String, x: Double, y: Double, z: Double) {
    let t = state.now
    let p = phaseAt(t).phase.key
    state.lines.append(String(format: "%.5f,%@,%.5f,%.5f,%.5f,%@", t, kind, x, y, z, p))
    guard kind == "accel" else { state.gyroCount += 1; return }
    state.accelCount += 1

    if !state.haveBase { state.base = (x, y, z); state.haveBase = true; return }
    let dx = x - state.base.0, dy = y - state.base.1, dz = z - state.base.2
    let dev = (dx * dx + dy * dy + dz * dz).squareRoot()
    let a = 0.01
    state.base = (state.base.0 + a * dx, state.base.1 + a * dy, state.base.2 + a * dz)
    state.meter = max(state.meter, dev)

    let threshold = max(0.015, 8 * state.noise)
    if dev > threshold, t - state.lastTrigger > 0.3, t > 1.0 {
        state.lastTrigger = t
        state.lastPeak = dev
        state.tapCount += 1
        state.ripples.append((t, min(1, dev / 0.15)))
        state.events.append(String(format: "%.5f,event,%.5f,%.5f,0,%@", t, dev, threshold, p))
    } else if dev < threshold {
        state.noise += 0.001 * (dev - state.noise)
    }
    // keep refining the peak for 50 ms after a trigger
    if t - state.lastTrigger < 0.05 { state.lastPeak = max(state.lastPeak, dev) }
}

func startSensors() -> Bool {
    wakeSensors()
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    hidManager = mgr
    let matches: [[String: Any]] = [
        [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: 3],
        [kIOHIDPrimaryUsagePageKey: 0xFF00, kIOHIDPrimaryUsageKey: 9],
    ]
    IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)
    guard IOHIDManagerOpen(mgr, 0) == kIOReturnSuccess else { return false }
    let found = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? []
    for d in found {
        let usage = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int ?? 0
        let size = IOHIDDeviceGetProperty(d, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 0
        guard size == 22, IOHIDDeviceOpen(d, 0) == kIOReturnSuccess else { continue }
        let s = Sensor(usage == 3 ? "accel" : "gyro")
        sensors.append(s)
        hidDevices.append(d)
        IOHIDDeviceRegisterInputReportCallback(d, s.buf, 64, { ctx, _, _, _, _, report, len in
            guard len >= 18, let ctx else { return }
            let s = Unmanaged<Sensor>.fromOpaque(ctx).takeUnretainedValue()
            func v(_ o: Int) -> Double {
                Double(UnsafeRawPointer(report).loadUnaligned(fromByteOffset: o, as: Int32.self)) / 65536.0
            }
            handleSample(kind: s.kind, x: v(6), y: v(10), z: v(14))
        }, Unmanaged.passUnretained(s).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }
    return sensors.contains { $0.kind == "accel" }
}

// MARK: - On-screen feedback

final class OverlayView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let t = state.now
        let top = NSPoint(x: bounds.midX, y: bounds.maxY)

        // Ripples from the notch on every detected spike
        state.ripples.removeAll { t - $0.t > 0.8 }
        for r in state.ripples {
            let k = (t - r.t) / 0.8
            let fade = 1 - k
            // flash along the top edge
            NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 0.7 * fade * fade).setFill()
            NSRect(x: 0, y: bounds.maxY - 10, width: bounds.width, height: 10).fill()
            for ring in 0..<3 {
                let radius = (60 + 520 * k) * (1 - 0.22 * Double(ring))
                let path = NSBezierPath(ovalIn: NSRect(x: top.x - radius, y: top.y - radius,
                                                       width: radius * 2, height: radius * 2))
                path.lineWidth = 4 + 10 * r.strength * fade
                NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 0.9 * fade).setStroke()
                path.stroke()
            }
        }

        // Instruction panel
        let (phase, remaining) = phaseAt(t)
        let panel = NSRect(x: bounds.midX - 400, y: bounds.maxY - 330, width: 800, height: 190)
        NSColor(calibratedWhite: 0.05, alpha: 0.88).setFill()
        NSBezierPath(roundedRect: panel, xRadius: 26, yRadius: 26).fill()

        let centre = NSMutableParagraphStyle(); centre.alignment = .center
        func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ colour: NSColor, y: CGFloat) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: colour, .paragraphStyle: centre,
            ]
            (s as NSString).draw(in: NSRect(x: panel.minX, y: y, width: panel.width, height: size * 1.4),
                                 withAttributes: attrs)
        }
        text(phase.text, 30, .bold, .white, y: panel.maxY - 62)
        if phase.key != "done" {
            text(String(format: "%.0f s left in this step", remaining.rounded(.up)), 17, .regular,
                 NSColor(calibratedWhite: 0.7, alpha: 1), y: panel.maxY - 98)
        }

        // Live shake meter (full bar = 0.2 g)
        let bar = NSRect(x: panel.minX + 60, y: panel.minY + 50, width: panel.width - 120, height: 14)
        NSColor(calibratedWhite: 0.25, alpha: 1).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 7, yRadius: 7).fill()
        let fill = NSRect(x: bar.minX, y: bar.minY, width: bar.width * min(1, state.meter / 0.2), height: bar.height)
        NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 1).setFill()
        NSBezierPath(roundedRect: fill, xRadius: 7, yRadius: 7).fill()
        state.meter *= 0.88

        let flash = t - state.lastTrigger < 0.4
        let status = state.tapCount == 0
            ? "Spikes detected: 0"
            : String(format: "Spikes detected: %d      last one: %.3f g", state.tapCount, state.lastPeak)
        text(status, 17, flash ? .bold : .medium,
             flash ? NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 1) : .white, y: panel.minY + 14)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    func applicationDidFinishLaunching(_ note: Notification) {
        guard startSensors() else {
            FileHandle.standardError.write("Could not open the accelerometer.\n".data(using: .utf8)!)
            exit(1)
        }
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()

        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            view.needsDisplay = true
            if state.now >= totalSeconds { self.finish() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func finish() {
        let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "tap-recording.csv"
        let body = (state.lines + state.events).joined(separator: "\n") + "\n"
        do {
            try body.write(toFile: out, atomically: true, encoding: .utf8)
            print("Saved \(out): \(state.accelCount) accel samples, \(state.gyroCount) gyro samples, " +
                  "\(state.tapCount) spikes detected live")
        } catch {
            print("Could not save \(out): \(error.localizedDescription)")
        }
        exit(0)
    }
}

setvbuf(stdout, nil, _IONBF, 0)
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
