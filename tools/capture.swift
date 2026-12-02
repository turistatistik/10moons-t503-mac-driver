// Logs raw HID input reports from the 10moons T503 (VID 0x08F2, PID 0x6811).
import Foundation
import IOKit.hid

let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0x08F2, kIOHIDProductIDKey: 0x6811] as CFDictionary)

var buffers: [UnsafeMutablePointer<UInt8>] = []
let cb: IOHIDReportCallback = { ctx, _, sender, _, reportID, report, len in
    let bytes = (0..<len).map { String(format: "%02x", report[$0]) }.joined(separator: " ")
    let dev = Unmanaged<IOHIDDevice>.fromOpaque(sender!).takeUnretainedValue()
    let usage = IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? 0
    if len >= 8 && report[0] == 5 {
        let st = report[1]
        let x = Int(report[2]) | Int(report[3]) << 8, y = Int(report[4]) | Int(report[5]) << 8, p = Int(report[6]) | Int(report[7]) << 8
        let what = st & 0x01 != 0 ? "TOUCH  " : (st & 0x40 != 0 ? "hover  " : "away   ")
        let btn = (st & 0x02 != 0 ? " +btn1" : "") + (st & 0x04 != 0 ? " +btn2" : "")
        print(String(format: "%@ status=%02x x=%4d y=%4d pressure=%4d", what, st, x, y, p) + btn + "   [" + bytes + "]")
    } else {
        print(String(format: "page=%04x id=%d len=%d: ", usage, reportID, len) + bytes)
    }
    fflush(stdout)
}

IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
print("open result: \(String(format: "0x%08x", r))")
let devs = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? []
print("devices: \(devs.count)")
for d in devs {
    let size = IOHIDDeviceGetProperty(d, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 64
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
    buffers.append(buf)
    let o = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeNone)); print(String(format: "  device open: 0x%08x", o))
    IOHIDDeviceRegisterInputReportCallback(d, buf, size, cb, nil)
    let up = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1; let u = IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1; print("  usagePage=\(String(format: "%04x", up)) usage=\(u) maxIn=\(size)")
}
let secs = Double(CommandLine.arguments.dropFirst().first ?? "20") ?? 20
CFRunLoopRunInMode(CFRunLoopMode.defaultMode, secs, false)
