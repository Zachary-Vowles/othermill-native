import Foundation

#if canImport(IOKit)
import IOKit
import IOKit.serial

/// Machine families (protocol spec §1).
public enum TinyGType: Int, Sendable, CaseIterable {
    case avrFTDI = 1     // 0403:* + "/FT230X" in registry path
    case armOpenMoko = 2 // 1D50:606D composite (control + data interfaces)
    case armAtmel = 3    // 03EB:6124

    public var arch: MachineArch { self == .avrFTDI ? .avr : .arm }
    public var label: String { self == .avrFTDI ? "AVR" : "ARM" }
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

// IOKit serial constants are not exported to Swift — values from IOKit/serial/IOSerialKeys.h
// and IOKit/usb/IOUSBKeys.h (verified against the qextserialport source usage).
private let kIOSerialBSDServiceValue = "IOSerialBSDClient"
private let kIOSerialBSDTypeKey = "IOSerialBSDType"
private let kIOSerialBSDAllTypes = "IOSerialBSDClientType"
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

    /// Enumerates IOSerialBSDClient services + AppleUSBCDC (mirrors
    /// QextSerialEnumeratorPrivate::getPortsInfoOSX).
    public static func ports() -> [DiscoveredPort] {
        var result: [DiscoveredPort] = []
        let master = kIOMainPortDefault
        if let dict = IOServiceMatching(kIOSerialBSDServiceValue) {
            var d = dict as! [String: Any]
            d[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
            result += iterate(d as CFDictionary, master)
        }
        if let dict = IOServiceNameMatching("AppleUSBCDC") {
            result += iterate(dict, master)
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
        if let pathName = IORegistryEntryCreateCFProperty(service, "IORegistryEntryName" as CFString,
                                                          kCFAllocatorDefault, 0) {
            _ = pathName.takeRetainedValue()
        }
        var ioPath = [CChar](repeating: 0, count: 512)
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
            if vid != 0 && pid != 0 && ifaceNumber != nil { break }
        }
        if current != service { IOObjectRelease(current) }

        return DiscoveredPort(path: pathCF, registryPath: registryPath,
                              interfaceNumber: ifaceNumber, vendorID: vid, productID: pid,
                              serialNumber: serial, productName: productName, locationID: location)
    }

    /// Groups ports into complete machines (§1.2).
    public static func machines() -> [DiscoveredMachine] {
        var byKey: [String: (type: TinyGType, control: String?, data: String?,
                             serial: String, name: String, location: UInt64)] = [:]
        for port in ports() {
            guard let type = tinyGType(vid: port.vendorID, pid: port.productID,
                                       registryPath: port.registryPath) else { continue }
            let key: String
            switch type {
            case .avrFTDI:
                // deviceKey: text after "/FT230X/" in the registry path
                if let r = port.registryPath.range(of: "/FT230X/") {
                    key = String(port.registryPath[r.upperBound...])
                } else { key = port.serialNumber + port.registryPath }
            case .armOpenMoko, .armAtmel:
                // deviceKey: first path section of the interface key (device node)
                let segs = port.registryPath.split(separator: "/").map(String.init)
                key = segs.count >= 2 ? segs[segs.count - 2] : port.serialNumber
            }
            var entry = byKey[key] ?? (type, nil, nil, port.serialNumber, port.productName, 0)
            switch type {
            case .avrFTDI, .armAtmel:
                entry.control = port.path
            case .armOpenMoko:
                if port.interfaceNumber == 0 { entry.control = port.path }
                else if port.interfaceNumber == 1 { entry.data = port.path }
            }
            entry.serial = entry.serial.isEmpty ? port.serialNumber : entry.serial
            entry.name = entry.name.isEmpty ? port.productName : entry.name
            entry.location = port.locationID
            byKey[key] = entry
        }
        var machines: [DiscoveredMachine] = []
        for (_, e) in byKey {
            guard let control = e.control else { continue }
            let complete: Bool
            switch e.type {
            case .armOpenMoko: complete = e.data != nil
            case .avrFTDI, .armAtmel: complete = true
            }
            guard complete else { continue }
            machines.append(DiscoveredMachine(type: e.type, controlPort: control,
                                              dataPort: e.data, serialNumber: e.serial,
                                              productName: e.name, locationID: e.location))
        }
        return machines.sorted { $0.controlPort < $1.controlPort }
    }
}
#endif
