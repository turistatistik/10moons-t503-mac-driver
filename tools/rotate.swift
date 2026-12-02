// Sends the T503's built-in rotation command (feature report 8), as 10moons' own Mac driver does.
// usage: rotate landscape|portrait
import Foundation
import IOKit.hid

let portrait = CommandLine.arguments.dropFirst().first == "portrait"
var cmd: [UInt8] = [0x08, 0x06, 0x00, portrait ? 0x01 : 0x00, 0, 0, 0, 0]
let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: 0x08F2, kIOHIDProductIDKey: 0x6811, kIOHIDMaxInputReportSizeKey: 8] as CFDictionary)
IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
for d in (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? [] {
    let r = IOHIDDeviceSetReport(d, kIOHIDReportTypeFeature, 8, &cmd, cmd.count)
    print(String(format: "sent %@: 0x%08x", portrait ? "portrait" : "landscape", r))
}
