// V199-07 首关的双渠道签名探针，不接入业务同步、CLI 或 MCP；Release 不编译本文件的实现。
#if DEBUG
import CloudKit
import Darwin
import Dispatch
import Foundation
import Security

/// 在初始化任何 SwiftUI Scene、AppDelegate 或用户数据库前分流显式的终端调用。
@main
private enum StarcatDebugEntryPoint {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.contains(V19907CloudKitProbe.flag) else {
            StarcatApp.main()
            return
        }

        // 让 CloudKit 的异步回调正常完成，但不进入 SwiftUI / AppKit 的事件循环。
        Task { exit(await V19907CloudKitProbe.run(arguments)) }
        dispatchMain()
    }
}

/// 只验证本轮的两条合成记录；不允许通过参数提供容器、记录名或字段值。
private enum V19907CloudKitProbe {
    static let flag = "--v19907-cloudkit-probe"
    private static let marker = "V19907-20261204-1738-3611"
    private static let container = "iCloud.com.starcat.app.debug"
    private static let recordType = "V19907Probe"
    private static let valueKey = "probeValue"

    private enum Channel: String {
        case store, direct

        var recordName: String { "\(marker)-\(rawValue)" }
        var initial: String { self == .store ? "S1" : "D1" }
        var updated: String { self == .store ? "D2" : "S2" }
    }

    private enum Operation: String {
        case create, read, update, delete
    }

    /// 不合规参数、签名和测试 host 都在构造 CKContainer 前退出；帮助也只做本地检查。
    static func run(_ arguments: [String]) async -> Int32 {
        let help = arguments == [flag, "--help"]
        let diagnosis = arguments == [flag, "diagnose"]
        let operation = arguments.count == 3 ? Operation(rawValue: arguments[1]) : nil
        let slot = arguments.count == 3 ? Channel(rawValue: arguments[2]) : nil
        guard help || diagnosis || (arguments.first == flag && operation != nil && slot != nil) else {
            return emit(["status": "error", "reason": "invalid_arguments"], exitCode: 64)
        }
        guard let channel = signedDevelopmentChannel() else {
            return emit(["status": "error", "reason": "development_signature_required"], exitCode: 1)
        }
        if !help && TestEnvironment.isRunning {
            return emit(["status": "error", "reason": "test_host"], exitCode: 1)
        }
        if diagnosis { return await diagnose(channel: channel) }
        guard let operation, let slot else {
            return emit([
                "status": "help", "channel": channel.rawValue, "environment": "Development",
                "usage": "\(flag) diagnose | \(flag) <create|read|update|delete> <store|direct>",
                "records": [Channel.store.recordName, Channel.direct.recordName],
            ], exitCode: 0)
        }
        // 各渠道只新建和清理自己的那条记录，只更新对端的新建记录。
        let allowed = switch operation {
        case .create, .delete: channel == slot
        case .update: channel != slot
        case .read: true
        }
        guard allowed else {
            return emit(["status": "error", "reason": "wrong_channel_for_operation"], exitCode: 64)
        }
        return await perform(operation, slot: slot, channel: channel)
    }

    /// 环境由当前主可执行文件的签入权限决定，不允许参数、默认容器或配置覆盖。
    private static func signedDevelopmentChannel() -> Channel? {
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil)
                as? String == "Development",
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
                as? [String] == [container],
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
                as? [String] == ["CloudKit"] else { return nil }
        switch Bundle.main.bundleIdentifier {
        case "com.starcat.app.store.debug": return .store
        case "com.starcat.app.direct.debug": return .direct
        default: return nil
        }
    }

    /// 与读写步骤独立：先保留 accountStatus 回调的枚举和错误，只在可用时读取固定 ID 的系统元数据。
    private static func diagnose(channel: Channel) async -> Int32 {
        let cloud = CKContainer(identifier: container)
        let (status, accountError): (CKAccountStatus, Error?) = await withCheckedContinuation { continuation in
            cloud.accountStatus { status, error in continuation.resume(returning: (status, error)) }
        }
        let statusName = switch status {
        case .available: "available"
        case .noAccount: "noAccount"
        case .restricted: "restricted"
        case .temporarilyUnavailable: "temporarilyUnavailable"
        case .couldNotDetermine: "couldNotDetermine"
        @unknown default: "unknown"
        }
        var result: [String: Any] = ["channel": channel.rawValue, "time": Date().ISO8601Format(),
                                     "account_status": statusName, "record_receipt": false]
        if let accountError {
            result["account_error"] = diagnosticErrorCodes(accountError)
            result["read"] = "skipped_account_error"
            return emit(result, exitCode: 1)
        }
        guard status == .available else {
            result["read"] = "skipped_account_unavailable"
            return emit(result, exitCode: 1)
        }

        let id = CKRecord.ID(recordName: Channel.store.recordName)
        do {
            // [] 不取业务字段；只看这一条的回执，整次请求失败不能证明记录不存在。
            let records = try await cloud.privateCloudDatabase.records(for: [id], desiredKeys: [])
            guard let receipt = records[id] else {
                result["read"] = "missing_receipt"
                return emit(result, exitCode: 1)
            }
            result["record_receipt"] = true
            let record = try receipt.get()
            let matched = record.recordID == id && record.recordType == recordType
            result["read"] = matched ? "found" : "unexpected_record"
            return emit(result, exitCode: matched ? 0 : 1)
        } catch {
            let nsError = error as NSError
            let absent = result["record_receipt"] as? Bool == true && nsError.domain == CKErrorDomain
                && nsError.code == CKError.Code.unknownItem.rawValue
            result["read"] = absent ? "not_found" : "error"
            result["read_error"] = diagnosticErrorCodes(error)
            return emit(result, exitCode: absent ? 3 : 1)
        }
    }

    /// 只摘取顶层及直接底层错误的系统域/码，不复制任意 domain、原始描述或 userInfo 字典。
    private static func diagnosticErrorCodes(_ failure: Error) -> [[String: Any]] {
        let error = failure as NSError
        let domains = [CKErrorDomain, "CKInternalErrorDomain", NSURLErrorDomain, NSPOSIXErrorDomain,
                       NSCocoaErrorDomain, NSOSStatusErrorDomain]
        return [error, error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { error in
            guard let error else { return nil }
            return ["domain": domains.contains(error.domain) ? error.domain : "other", "code": error.code]
        }
    }

    /// 每条命令只用默认 zone 的一个具体 ID。读取不复用保存回执，也没有本地缓存或业务库兜底。
    private static func perform(_ operation: Operation, slot: Channel, channel: Channel) async -> Int32 {
        let database = CKContainer(identifier: container).privateCloudDatabase
        let id = CKRecord.ID(recordName: slot.recordName)
        var result: [String: Any] = ["channel": channel.rawValue, "operation": operation.rawValue, "record": slot.recordName]

        func probeValue(_ record: CKRecord) -> String? {
            guard record.recordID == id, record.recordType == recordType,
                  let value = record[valueKey] as? String,
                  value == slot.initial || value == slot.updated else { return nil }
            return value
        }

        // 非白名单值只报错误，不把意外云端内容写到终端或带入更新/删除操作。
        func unexpectedRecord() -> Int32 {
            result["status"] = "error"
            result["reason"] = "unexpected_record"
            return emit(result, exitCode: 1)
        }

        do {
            switch operation {
            case .create:
                let record = CKRecord(recordType: recordType, recordID: id)
                record[valueKey] = slot.initial
                guard let value = probeValue(try await database.save(record)), value == slot.initial else {
                    return unexpectedRecord()
                }
                result["source"] = "cloudkit_save"
                result["value"] = value
            case .read:
                guard let value = probeValue(try await database.record(for: id)) else { return unexpectedRecord() }
                result["source"] = "cloudkit_fetch"
                result["value"] = value
            case .update:
                // 用新取回的记录版本更新，避免盲写或在目标不存在时悄悄创建记录。
                let record = try await database.record(for: id)
                guard probeValue(record) == slot.initial else { return unexpectedRecord() }
                record[valueKey] = slot.updated
                guard let value = probeValue(try await database.save(record)), value == slot.updated else {
                    return unexpectedRecord()
                }
                result["source"] = "cloudkit_save"
                result["value"] = value
            case .delete:
                let record = try await database.record(for: id)
                guard probeValue(record) != nil else { return unexpectedRecord() }
                guard try await database.deleteRecord(withID: id) == id else { return unexpectedRecord() }
                result["source"] = "cloudkit_delete"
            }
            result["status"] = "ok"
            return emit(result, exitCode: 0)
        } catch {
            let error = error as NSError
            if error.domain == CKErrorDomain {
                result["ck_error_code"] = error.code
                // 只有独立的精确单条 fetch 返回 unknownItem 才是不存在证据。
                if operation == .read, error.code == CKError.Code.unknownItem.rawValue {
                    result["status"] = "not_found"
                    result["source"] = "cloudkit_fetch"
                    return emit(result, exitCode: 3)
                }
            }
            result["status"] = "error"
            result["reason"] = error.domain == CKErrorDomain ? "cloudkit_error" : "unexpected_error"
            return emit(result, exitCode: 1)
        }
    }

    /// 只序列化显式白名单字段，不打印 NSError 描述、userInfo 或账号信息。
    private static func emit(_ result: [String: Any], exitCode: Int32) -> Int32 {
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else {
            print(#"{"status":"error","reason":"json_encoding_failed"}"#)
            return 1
        }
        print(String(decoding: data, as: UTF8.self))
        return exitCode
    }
}
#endif
