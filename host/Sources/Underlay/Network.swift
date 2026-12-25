import Foundation
import SystemConfiguration
import vmnet

/// The machine stores the BSD interface name, never a command or socket path.
/// External socket_vmnet bridges are installed by the Mac's administrator.
enum LAN {
    static var interfaceNames: [String: String] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            NSLog("Underlay: could not enumerate network interface names")
            return [:]
        }
        var names: [String: String] = [:]
        for interface in interfaces {
            guard let bsd = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? else { continue }
            names[bsd] = name
        }
        return names
    }

    static func label(for bsd: String, names: [String: String]) -> String {
        guard let name = names[bsd]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name != bsd else { return bsd }
        return name.hasSuffix("(\(bsd))") ? name : "\(name) (\(bsd))"
    }

    static var hostInterfaces: [String] {
        guard let interfaces = vmnet_copy_shared_interface_list() else {
            NSLog("Underlay: could not enumerate interfaces for bridging")
            return []
        }
        return (0..<xpc_array_get_count(interfaces)).compactMap { index in
            xpc_array_get_string(interfaces, index).map { String(cString: $0) }
        }.sorted()
    }

    static func interfaces(in directory: String) -> [String: String] {
        let prefix = "socket_vmnet.bridged."
        let fm = FileManager.default
        var result: [String: String] = [:]
        for name in (try? fm.contentsOfDirectory(atPath: directory)) ?? [] where name.hasPrefix(prefix) {
            let nic = String(name.dropFirst(prefix.count))
            guard nic.wholeMatch(of: #/[a-zA-Z]+[0-9]+/#) != nil else { continue }
            let path = (directory as NSString).appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  attrs[.type] as? FileAttributeType == .typeSocket else { continue }
            result[nic] = path
        }
        return result
    }

    static var available: [String: String] {
        ["/var/run", "/opt/homebrew/var/run", "/usr/local/var/run"].reduce(into: [:]) {
            $0.merge(interfaces(in: $1)) { first, _ in first }
        }
    }
}
