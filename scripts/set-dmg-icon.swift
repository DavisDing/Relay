import Foundation

// Embed the icon in the UDIF data fork so downloads retain it without xattrs.
// Finder's custom icon resource ID is -16455. Preserve all disk block resources.
func run(_ tool: String, _ arguments: [String]) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "RelayDMGIcon", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(tool) \(arguments[0]) failed"])
    }
    return data
}

func resources(of image: String) throws -> [String: Any] {
    let data = try run("hdiutil", ["udifderez", "-xml", image])
    guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        throw NSError(domain: "RelayDMGIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Invalid disk image resources"])
    }
    return result
}

// The app keeps its full ICNS. For the DMG file's second copy, keep the
// original 16–256 pt artwork at both scales (up to 512 physical pixels).
func diskImageIcon(from source: URL, in directory: URL) throws -> Data {
    let icon = try Data(contentsOf: source)
    guard icon.count >= 8, icon.prefix(4) == Data("icns".utf8),
          icon.dropFirst(4).prefix(4).reduce(UInt64(0), { ($0 << 8) | UInt64($1) }) == UInt64(icon.count) else {
        throw NSError(domain: "RelayDMGIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Invalid ICNS icon"])
    }
    let iconset = directory.appendingPathComponent("Relay.iconset")
    let output = directory.appendingPathComponent("Relay.icns")
    _ = try run("iconutil", ["-c", "iconset", "-o", iconset.path, source.path])
    for name in ["icon_512x512.png", "icon_512x512@2x.png"] {
        try FileManager.default.removeItem(at: iconset.appendingPathComponent(name))
    }
    _ = try run("iconutil", ["-c", "icns", "-o", output.path, iconset.path])
    return try Data(contentsOf: output)
}

do {
    guard CommandLine.arguments.count == 3 else {
        throw NSError(domain: "RelayDMGIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Usage: set-dmg-icon.swift <icon.icns> <image.dmg>"])
    }
    let iconURL = URL(fileURLWithPath: CommandLine.arguments[1])
    let image = CommandLine.arguments[2]
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("relay-dmg-icon-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let icon = try diskImageIcon(from: iconURL, in: temporary)
    let original = try resources(of: image)
    guard original["blkx"] != nil else {
        throw NSError(domain: "RelayDMGIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Missing UDIF block resources"])
    }
    let resourceURL = temporary.appendingPathComponent("icon.plist")
    let entry: [String: Any] = ["Attributes": "0x0000", "ID": "-16455", "Name": "", "Data": icon]
    let xml = try PropertyListSerialization.data(fromPropertyList: ["icns": [entry]], format: .xml, options: 0)
    try xml.write(to: resourceURL, options: .atomic)
    _ = try run("hdiutil", ["udifrez", image, "-xml", resourceURL.path])
    let updated = try resources(of: image)
    guard let icons = updated["icns"] as? [[String: Any]],
          let customIcon = icons.first(where: { $0["ID"] as? String == "-16455" }),
          customIcon["Data"] as? Data == icon else {
        throw NSError(domain: "RelayDMGIcon", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Embedded DMG icon verification failed"])
    }
    for (key, value) in original where key != "icns" {
        guard NSDictionary(dictionary: [key: value]).isEqual(to: [key: updated[key] as Any]) else {
            throw NSError(domain: "RelayDMGIcon", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Embedding the icon changed \(key) resources"])
        }
    }
    print("VERIFIED: embedded DMG icon (\(icon.count) bytes); disk resources preserved.")
} catch {
    FileHandle.standardError.write(Data("DMG icon: \(error.localizedDescription)\n".utf8))
    exit(1)
}
