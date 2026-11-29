import Foundation

/// A delivery is a snapshot of each person's Good originals, including companions.
/// A new delivery folder is published only after every selected copy succeeds.
public enum ShootPeopleExporter {
    static let markerName = ".opencull-people-delivery"

    private struct DeliveryError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    public static func export(_ groups: [Int: [PhotoItem]], from shoot: URL, to destination: URL,
                              validate: (PhotoItem) -> Bool = { _ in true },
                              progress: (Int, Int) -> Void = { _, _ in }) throws -> URL {
        let fm = FileManager.default
        let total = groups.values.reduce(0) { $0 + $1.count }
        guard total > 0 else { throw DeliveryError("There are no Good photos to export.") }
        let base = shoot.resolvingSymlinksInPath().standardizedFileURL
        let stage = destination.appendingPathComponent(".opencull-people-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        try Data("OpenCull people delivery v1\n".utf8).write(to: stage.appendingPathComponent(markerName))
        var done = 0
        for person in groups.keys.sorted() {
            guard person > 0 else { throw DeliveryError("Invalid person number.") }
            let folder = stage.appendingPathComponent("Person \(person)", isDirectory: true)
            var copied: [URL: URL] = [:]
            for photo in groups[person] ?? [] {
                guard validate(photo) else { throw DeliveryError("\(photo.fileName) changed. Reopen the shoot before exporting.") }
                var sources = photo.allFiles
                let sidecar = XMPSidecar.sidecarURL(for: photo.url)
                if (try? fm.attributesOfItem(atPath: sidecar.path)) != nil { sources.append(sidecar) }
                for source in sources {
                    guard try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular
                    else { throw DeliveryError("Could not copy the original file \(source.lastPathComponent).") }
                    let canonical = source.resolvingSymlinksInPath().standardizedFileURL
                    let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
                    guard canonical.path.hasPrefix(prefix) else { throw DeliveryError("A source file is outside this shoot.") }
                    let relative = String(canonical.path.dropFirst(prefix.count))
                    let target = folder.appendingPathComponent(relative)
                    if copied[target] == canonical { continue }
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: canonical, to: target)
                    copied[target] = canonical
                }
                guard validate(photo) else { throw DeliveryError("\(photo.fileName) changed during export. Reopen the shoot and try again.") }
                done += 1
                progress(done, total)
            }
        }

        let name = shoot.lastPathComponent + " – People"
        var number = 1
        while true {
            let target = destination.appendingPathComponent(number == 1 ? name : "\(name) (\(number))", isDirectory: true)
            do { try fm.moveItem(at: stage, to: target); return target }
            catch let error as CocoaError where error.code == .fileWriteFileExists { number += 1 }
        }
    }
}
