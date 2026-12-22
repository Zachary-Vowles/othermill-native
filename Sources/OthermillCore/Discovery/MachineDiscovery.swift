import Foundation

#if canImport(IOKit)
import IOKit
import IOKit.serial

/// Machine families (protocol spec §1).
public enum TinyGType: Int, Sendable, CaseIterable {
    case avrFTDI = 1     // 0403:* + "/FT230X" in registry path
    case armOpenMoko = 2 // 1D50:606D composite (control + data interfaces)
    case armAtmel = 3    // 03EB:6124 — the chip's bootloader, not a running mill

    public var arch: MachineArch { self == .avrFTDI ? .avr : .arm }
    public var label: String { self == .avrFTDI ? "AVR" : "ARM" }
    /// False for a mill waiting for a firmware update: it speaks the SAM-BA
    /// bootloader protocol, so it must never be sent G-code or settings.
    public var runsMillFirmware: Bool { self != .armAtmel }
}

/// One discovered serial-capable USB interface.
public struct DiscoveredPort: Sendable, Hashable {
    public var path: String           // /dev/cu.…
    public var registryPath: String   // IOService plane path
    public var interfaceNumber: Int?  // IOUSBHostInterface bInterfaceNumber
    public var vendorID: Int
    public var productID: Int
    public var serialNumber: String
    public var productName: String
    public var locationID: UInt64
}

// IOKit serial constants are not exported to Swift — exact values from
// IOKit/serial/IOSerialKeys.h (the earlier "IOSerialBSDType"/"IOSerialBSDClientType"
// pair was swapped and matched zero ports — review P1-1).
private let kIOSerialBSDServiceValue = "IOSerialBSDClient"
private let kIOSerialBSDTypeKey = "IOSerialBSDClientType"
private let kIOSerialBSDAllTypes = "IOSerialStream"
private let kUSBSerialNumberStringKey = "USB Serial Number"
private let kUSBVendorIDKey = "idVendor"
private let kUSBProductIDKey = "idProduct"

/// A complete machine: grouped ports with roles assigned (§1.2).
public struct DiscoveredMachine: Sendable, Hashable {
    public var type: TinyGType
    public var controlPort: String
    public var dataPort: String?
    public var serialNumber: String
    public var productName: String
    public var locationID: UInt64

    public var deviceKey: String { "\(type.rawValue):\(serialNumber):\(locationID)" }

    public init(type: TinyGType, controlPort: String, dataPort: String?,
                serialNumber: String, productName: String, locationID: UInt64) {
        self.type = type
        self.controlPort = controlPort
        self.dataPort = dataPort
        self.serialNumber = serialNumber
        self.productName = productName
        self.locationID = locationID
    }
}

public enum MachineDiscovery {

    /// VID/PID match table (§1.1).
    public static func tinyGType(vid: Int, pid: Int, registryPath: String) -> TinyGType? {
        if vid == 0x1D50 && pid == 0x606D { return .armOpenMoko }
        if vid == 0x0403 { // any FTDI PID — but the app requires FT230X in the path
            return registryPath.contains("FT230X") ? .avrFTDI : nil
        }
        if vid == 0x03EB && pid == 0x6124 { return .armAtmel }
        return nil
    }

    /// Enumerates all IOSerialBSDClient services (mirrors
    /// QextSerialEnumeratorPrivate::getPortsInfoOSX). The "AppleUSBCDC"
    /// second pass from qextserialport is dropped: that nub carries no
    /// callout device, so it only produced nil entries.
    public static func ports() -> [DiscoveredPort] {
        var result: [DiscoveredPort] = []
        let master = kIOMainPortDefault
        if let dict = IOServiceMatching(kIOSerialBSDServiceValue) {
            var d = dict as! [String: Any]
            d[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
            result += iterate(d as CFDictionary, master)
        }
        // de-dup by path
        var seen = Set<String>()
        return result.filter { seen.insert($0.path).inserted }
    }

    private static func iterate(_ matching: CFDictionary, _ master: io_service_t) -> [DiscoveredPort] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(master, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports: [DiscoveredPort] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let p = portInfo(service) { ports.append(p) }
        }
        return ports
    }

    private static func portInfo(_ service: io_service_t) -> DiscoveredPort? {
        // callout device: /dev/cu.…
        guard let pathCF = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString,
                                                           kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String else { return nil }

        var registryPath = ""
        var ioPath = [CChar](repeating: 0, count: 1024)
        if IORegistryEntryGetPath(service, kIOServicePlane, &ioPath) == KERN_SUCCESS {
            registryPath = String(cString: ioPath)
        }

        var ifaceNumber: Int?
        var vid = 0, pid = 0
        var serial = "", productName = ""
        var location: UInt64 = 0

        // walk up to the USB interface + device
        var parent: io_registry_entry_t = 0
        var current = service
        while IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS {
            if current != service { IOObjectRelease(current) }
            current = parent
            if ifaceNumber == nil,
               let num = IORegistryEntryCreateCFProperty(parent, "bInterfaceNumber" as CFString,
                                                          kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber {
                ifaceNumber = num.intValue
            }
            if let num = IORegistryEntryCreateCFProperty(parent, kUSBVendorIDKey as CFString,
                                                          kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber, vid == 0 {
                vid = num.intValue
            }
            if let num = IORegistryEntryCreateCFProperty(parent, kUSBProductIDKey as CFString,
                                                          kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber, pid == 0 {
                pid = num.intValue
            }
            if let num = IORegistryEntryCreateCFProperty(parent, "locationID" as CFString,
                                                          kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber, location == 0 {
                location = num.uint64Value
            }
            if let s = IORegistryEntryCreateCFProperty(parent, kUSBSerialNumberStringKey as CFString,
                                                        kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, serial.isEmpty {
                serial = s
            }
            if let s = IORegistryEntryCreateCFProperty(parent, "USB Product Name" as CFString,
                                                        kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, productName.isEmpty {
                productName = s
            }
            // keep walking to the device root so serial number + product name
            // are always captured (early break can stop at the interface node)
            if location != 0 && vid != 0 && pid != 0 && !serial.isEmpty && !productName.isEmpty {
                break
            }
        }
        if current != service { IOObjectRelease(current) }

        return DiscoveredPort(path: pathCF, registryPath: registryPath,
                              interfaceNumber: ifaceNumber, vendorID: vid, productID: pid,
                              serialNumber: serial, productName: productName, locationID: location)
    }

    /// True when an ARM mill is waiting for a firmware update. An Arduino Due
    /// in the same state looks identical.
    public static func millInUpdateMode() -> Bool {
        ports().contains {
            tinyGType(vid: $0.vendorID, pid: $0.productID, registryPath: $0.registryPath) == .armAtmel
        }
    }

    /// Groups ports into complete machines (§1.2).
    public static func machines() -> [DiscoveredMachine] {
        struct Bucket {
            var type: TinyGType
            var ports: [(iface: Int, path: String)]
            var serial: String
            var name: String
            var location: UInt64
        }
        var byKey: [String: Bucket] = [:]
        for port in ports() {
            guard let type = tinyGType(vid: port.vendorID, pid: port.productID,
                                       registryPath: port.registryPath),
                  type.runsMillFirmware else { continue }
            // Group by the physical USB device: locationID (+ serial) is shared
            // by all interfaces of a composite device (review P0 discovery fix).
            let key = "\(type.rawValue)-\(port.locationID)-\(port.serialNumber)"
            var b = byKey[key] ?? Bucket(type: type, ports: [], serial: port.serialNumber,
                                         name: port.productName, location: port.locationID)
            b.ports.append((port.interfaceNumber ?? Int.max, port.path))
            b.serial = b.serial.isEmpty ? port.serialNumber : b.serial
            b.name = b.name.isEmpty ? port.productName : b.name
            byKey[key] = b
        }
        var machines: [DiscoveredMachine] = []
        for (_, b) in byKey {
            switch b.type {
            case .avrFTDI, .armAtmel:
                guard let control = b.ports.min(by: { $0.iface < $1.iface })?.path else { continue }
                machines.append(DiscoveredMachine(type: b.type, controlPort: control,
                                                  dataPort: nil, serialNumber: b.serial,
                                                  productName: b.name, locationID: b.location))
            case .armOpenMoko:
                // Dual-CDC composite: control = interface 0, data = the other
                // interface. A SINGLE visible port may be the data interface
                // (enumeration race at plug-in) — never bind it as the control
                // port (issue 19): skip until both interfaces are present.
                guard b.ports.count >= 2,
                      let control = b.ports.first(where: { $0.iface == 0 })?.path else { continue }
                let data = b.ports.filter { $0.iface != 0 }
                    .min(by: { $0.iface < $1.iface })?.path
                machines.append(DiscoveredMachine(type: b.type, controlPort: control,
                                                  dataPort: data, serialNumber: b.serial,
                                                  productName: b.name, locationID: b.location))
            }
        }
        return machines.sorted { $0.controlPort < $1.controlPort }
    }
}
#endif
