import Foundation
import PacerCore
import PacerEngineSupport

private struct AccountBinding: Decodable {
    let provider: String
    let token, alertBound, alertBoundUSD, selectedAccount, userAgent: String?
}

@_cdecl("pacer_account_read_create_v1")
public func pacerAccountReadCreate(_ bytes: UnsafePointer<UInt8>?, _ count: Int32) -> UnsafeMutableRawPointer? {
    guard let bytes, count > 0, count <= 65536,
          let binding = try? JSONDecoder().decode(AccountBinding.self, from: Data(bytes: bytes, count: Int(count))) else { return nil }
    let read: NativeAccountRead
    switch binding.provider {
    case "workbuddy", "workbuddy-ai":
        read = .init(workBuddyChina: binding.provider == "workbuddy", selectedAccount: binding.selectedAccount, userAgent: binding.userAgent)
    default: return nil
    }
    return Unmanaged.passRetained(read).toOpaque()
}

/// Status zero asks for the first request. A negative status reports a transport failure.
@_cdecl("pacer_account_read_step_v1")
public func pacerAccountReadStep(_ handle: UnsafeMutableRawPointer?, _ status: Int32, _ json: Int32,
                                 _ challenge: Int32, _ authenticate: Int32, _ data: UnsafePointer<UInt8>?, _ count: Int32,
                                 _ output: UnsafeMutablePointer<UInt8>?, _ capacity: Int32) -> Int32 {
    guard let handle, let output, count >= 0, count <= 262145, capacity > 0 else { return 0 }
    let read = Unmanaged<NativeAccountRead>.fromOpaque(handle).takeUnretainedValue()
    if status < 0 { read.transportFailed() }
    if status > 0 {
        read.receive(status: Int(status), contentType: json != 0 ? "application/json" : nil, challenge: challenge != 0,
                     authenticate: authenticate != 0, data: data.map { Data(bytes: $0, count: Int(count)) } ?? Data())
    }
    guard let bytes = try? JSONEncoder().encode(read.step), bytes.count <= Int(capacity) else { return 0 }
    bytes.copyBytes(to: output, count: bytes.count)
    return Int32(bytes.count)
}

@_cdecl("pacer_account_read_destroy_v1")
public func pacerAccountReadDestroy(_ handle: UnsafeMutableRawPointer?) {
    if let handle { Unmanaged<NativeAccountRead>.fromOpaque(handle).release() }
}

#if os(Windows)
private final class WalletTask {
    let task: Task<Void, Never>
    init(_ task: Task<Void, Never>) { self.task = task }
}

@_cdecl("pacer_deepseek_wallet_start_v1")
public func pacerWalletStart(_ bytes: UnsafePointer<UInt8>?, _ count: Int32, _ context: Int,
                             _ complete: @escaping @convention(c) (Int, UnsafePointer<UInt8>?, Int32) -> Void) -> UnsafeMutableRawPointer? {
    guard let bytes, count > 0, count <= 65536,
          let profile = try? JSONDecoder().decode(AccountBinding.self, from: Data(bytes: bytes, count: Int(count))),
          profile.provider == "deepseek", let token = profile.token else { return nil }
    let task = Task.detached(priority: .utility) {
        do {
            let result = try await WindowsAccountBalance.read(token: token, alertBound: profile.alertBound, alertBoundUSD: profile.alertBoundUSD)
            let data = try JSONEncoder().encode(result)
            data.withUnsafeBytes { buffer in complete(context, buffer.bindMemory(to: UInt8.self).baseAddress, Int32(buffer.count)) }
        } catch { complete(context, nil, 0) }
    }
    return Unmanaged.passRetained(WalletTask(task)).toOpaque()
}

@_cdecl("pacer_deepseek_wallet_cancel_v1")
public func pacerWalletCancel(_ handle: UnsafeMutableRawPointer?) {
    if let handle { Unmanaged<WalletTask>.fromOpaque(handle).takeUnretainedValue().task.cancel() }
}

@_cdecl("pacer_deepseek_wallet_release_v1")
public func pacerWalletRelease(_ handle: UnsafeMutableRawPointer?) {
    if let handle { Unmanaged<WalletTask>.fromOpaque(handle).release() }
}
#endif
