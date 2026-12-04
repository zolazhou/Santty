import Foundation

/// Sendable, Codable representation of arbitrary JSON values for native agent protocols
/// (ACP, Codex app-server, Pi RPC) without coupling to Herdr internals.
enum AgentJSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([AgentJSONValue])
    case object([String: AgentJSONValue])

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case let .int(value): return Int(exactly: value)
        case let .double(value) where value.isFinite && value.rounded() == value:
            return Int(exactly: value)
        default: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case let .int(value): return value
        case let .double(value) where value.isFinite && value.rounded() == value:
            return Int64(exactly: value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .double(value): return value
        case let .int(value): return Double(value)
        default: return nil
        }
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var arrayValue: [AgentJSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var objectValue: [String: AgentJSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    subscript(key: String) -> AgentJSONValue? {
        objectValue?[key]
    }

    subscript(index: Int) -> AgentJSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }

    func decode<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try decoder.decode(type, from: data)
    }

    static func encode<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) throws -> AgentJSONValue {
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(AgentJSONValue.self, from: data)
    }

    func prettyPrintedString() -> String {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let formatted = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: formatted, encoding: .utf8)
        else {
            if let string = stringValue { return string }
            if let data = try? JSONEncoder().encode(self), let raw = String(data: data, encoding: .utf8) {
                return raw
            }
            return ""
        }
        return string
    }
}

extension AgentJSONValue: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AgentJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AgentJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

extension AgentJSONValue: ExpressibleByNilLiteral {
    init(nilLiteral: ()) { self = .null }
}

extension AgentJSONValue: ExpressibleByBooleanLiteral {
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension AgentJSONValue: ExpressibleByIntegerLiteral {
    init(integerLiteral value: Int64) { self = .int(value) }
}

extension AgentJSONValue: ExpressibleByFloatLiteral {
    init(floatLiteral value: Double) { self = .double(value) }
}

extension AgentJSONValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}

extension AgentJSONValue: ExpressibleByArrayLiteral {
    init(arrayLiteral elements: AgentJSONValue...) { self = .array(elements) }
}

extension AgentJSONValue: ExpressibleByDictionaryLiteral {
    init(dictionaryLiteral elements: (String, AgentJSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}
