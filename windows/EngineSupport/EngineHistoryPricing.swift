import CryptoKit
import Foundation
import PacerCore

extension EngineRuntime {
    enum PricingFailure: String, Error { case pricingUnreadable, pricingChanged, pricingInvalid }

    func installHistoryPricing(_ params: EngineCommand.Parameters?) async -> Result<[String: Any], PricingFailure> {
        guard let path = params?.path, WindowsURLHandler.localDrivePath(path),
              let sha256 = params?.sha256 else { return .failure(.pricingInvalid) }
        guard let (file, digest) = try? await Task.detached(priority: .utility, operation: {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            try WindowsLocalProfileStorage().validate(url)
            let file = try WindowsFileSystem().readRegularFile(url, maximumBytes: HistoryPricingFeed.maximumBytes)
            let digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
            return (file, digest)
        }).value else { return .failure(.pricingUnreadable) }
        guard digest == sha256 else { return .failure(.pricingChanged) }
        guard let bundled = try? HistoryPricing.bundled(), let current = try? HistoryPricing.current()
        else { return .failure(.pricingInvalid) }
        do {
            // The host verified the Ed25519 signature before sending the file digest.
            let table = try HistoryPricingFeed.accept(file, bundled: bundled, current: current, verify: { _, _ in true })
            HistoryPricing.use(table)
            return .success(["revision": table.revision, "status": "installed"])
        } catch HistoryPricingFeed.Rejection.stale {
            struct Revision: Decodable { let revision: String }
            guard let newline = file.firstIndex(of: 0x0A),
                  let candidate = try? JSONDecoder().decode(Revision.self, from: file.suffix(from: newline + 1))
            else { return .failure(.pricingInvalid) }
            var value: [String: Any] = ["revision": current.revision, "status": "current"]
            if candidate.revision <= bundled.revision { value["bundled"] = true }
            return .success(value)
        } catch { return .failure(.pricingInvalid) }
    }
}
