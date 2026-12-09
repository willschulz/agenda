import Foundation
import MachO

/// Whether this process may use CloudKit at all.
///
/// `CKContainer(identifier:)` traps (EXC_BREAKPOINT) in a process without
/// the iCloud entitlement, so an unsigned simulator build
/// (`CODE_SIGNING_ALLOWED=NO`) used to crash at launch as soon as any
/// CloudKit code ran. Every CloudKit entry point in the app checks this
/// first, so such builds just run offline.
enum AgendaCloudKit {
    /// False when `AGENDA_DISABLE_CLOUDKIT=1` (tests) or when the build
    /// has no CloudKit entitlement.
    static let isAvailable: Bool = {
        if ProcessInfo.processInfo.environment["AGENDA_DISABLE_CLOUDKIT"] == "1" {
            return false
        }
        return hasCloudKitEntitlement
    }()

    /// On a device, an app runs only when it is signed with its
    /// provisioning profile, which carries the iCloud entitlement. In the
    /// simulator, Xcode embeds the entitlements in the main executable's
    /// `__TEXT,__entitlements` section when it signs the build; an unsigned
    /// build has no such section.
    static var hasCloudKitEntitlement: Bool {
#if targetEnvironment(simulator)
        return entitlementsAllowCloudKit(simulatedEntitlements())
#else
        return true
#endif
    }

    /// True when the entitlements plist lists CloudKit among its iCloud
    /// services.
    static func entitlementsAllowCloudKit(_ plist: Data?) -> Bool {
        guard let plist,
              let dict = try? PropertyListSerialization.propertyList(from: plist, format: nil)
                as? [String: Any],
              let services = dict["com.apple.developer.icloud-services"] as? [String]
        else { return false }
        return services.contains("CloudKit")
    }

    /// The main executable's `__TEXT,__entitlements` section, if any.
    static func simulatedEntitlements() -> Data? {
        guard let header = mainExecutableHeader() else { return nil }
        var size: UInt = 0
        let raw = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            getsectiondata($0, "__TEXT", "__entitlements", &size)
        }
        guard let raw, size > 0 else { return nil }
        return Data(bytes: raw, count: Int(size))
    }

    private static func mainExecutableHeader() -> UnsafePointer<mach_header>? {
        let target = Bundle.main.executableURL?.resolvingSymlinksInPath().path
        for index in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(index) else { continue }
            let path = URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath().path
            if path == target { return _dyld_get_image_header(index) }
        }
        return _dyld_get_image_header(0)
    }
}
