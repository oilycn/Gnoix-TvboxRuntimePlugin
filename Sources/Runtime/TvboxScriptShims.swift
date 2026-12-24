//
//  TvboxScriptShims.swift
//  TvboxRuntimePlugin
//
//  SPDX-License-Identifier: GPL-3.0-only
//  为复用的上游 QuickJS ScriptRuntime 提供最小宿主类型适配。
//

import Foundation
import CommonCrypto

enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int.self) { self = .number(Double(value)); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var string: String? { if case .string(let v) = self { return v }; return nil }
    var int: Int? {
        switch self {
        case .number(let v): return Int(v)
        case .string(let v): return Int(v)
        case .bool(let v): return v ? 1 : 0
        default: return nil
        }
    }
    var double: Double? { if case .number(let v) = self { return v }; return nil }
    var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
    var object: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
}

struct Site {
    var key: String
    var api: String
    var ext: String
    var raw: [String: JSONValue] = [:]
    var sourceKey: String { key }
    var liteScript: JSONValue? { nil }
    func pluginExtension(origin: URL) -> JSONValue? {
        ext.isEmpty ? nil : .string(ext)
    }
}

struct HTTPClient {}

enum WebAddress {
    static func resolve(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed) { return url }
        return trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
    }

    static func resolve(_ text: String, relativeTo base: URL) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = URL(string: trimmed, relativeTo: base)?.absoluteURL { return direct }
        return trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
    }
}

enum PluginChecksum {
    static func sha256(_ data: Data) -> String {
        var hash = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = CC_SHA256(base, CC_LONG(data.count), &hash) }
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}

final class Diagnostics {
    enum Level { case info, warning, error }
    static let shared = Diagnostics()
    func record(_ level: Level, _ category: String, _ message: String) {
        let prefix = level == .error ? "❌" : (level == .warning ? "⚠️" : "ℹ️")
        TvboxEmbeddedHost.shared.appendDiagnosticLog("\(prefix) [JS/\(category)] \(String(message.prefix(500)))")
    }
}

final class DriveAccess {
    var payload: JSONValue = .object([:])
    var values: [String: String] = [:]
    static var call: DriveAccess?
    init() {}
    func absorb(_ envelope: [String: JSONValue]) {}
}

enum PluginFailure {
    static func message(_ envelope: [String: JSONValue]) -> String? {
        guard let text = envelope["error"]?.string, !text.isEmpty else { return nil }
        return text
    }
    static func diagnostic(source: String, _ envelope: [String: JSONValue]) -> String {
        "source=\(source) error=\(envelope["error"]?.string ?? "")"
    }
}

enum TVError: Error, LocalizedError {
    case unsupported(String)
    var errorDescription: String? {
        switch self { case .unsupported(let message): return message }
    }
}

enum L10n {
    static func text(_ format: String, _ args: CVarArg...) -> String {
        args.isEmpty ? format : String(format: format, arguments: args)
    }
}

enum ImportedFiles {
    static func data(at url: URL) -> Data? { nil }
}

final class DeveloperServer {
    static let shared = DeveloperServer()
    func log(source: String, _ argument: String) {}
    func reports(_ url: URL) -> Bool { false }
}

enum PrivateScript {
    static func header(of data: Data) -> String? { nil }
    static func open(_ text: String) throws -> String { text }
    static func openIfSealed(_ text: String) throws -> String { text }
}
