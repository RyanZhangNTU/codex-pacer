import AudioToolbox
import Foundation

enum MacTaskAlertSound {
    private static let directory = URL(fileURLWithPath: "/System/Library/Sounds", isDirectory: true)
    static let names: [String] = {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "aiff" }.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }()

    static func play(_ name: String) {
        let url = directory.appendingPathComponent(name).appendingPathExtension("aiff")
        var sound: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &sound) == noErr else { return }
        let id = sound
        AudioServicesPlayAlertSoundWithCompletion(id) { AudioServicesDisposeSystemSoundID(id) }
    }
}
