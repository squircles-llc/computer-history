import Foundation
import Testing
@testable import App

/// Checks an answer against the form its tool describes, as a client that checks answers does.
/// It is stricter in one way: a field that the form does not name is a fault here, so that
/// none is ever given without a description.
enum AnswerForm {
    /// What always stands in the answer of a tool, by which an answer alone tells whose it is.
    private static let marks = ["results": "search", "items": "timeline", "screens": "moment", "apps": "apps", "people": "people", "devices": "devices"]

    static func faults(of result: [String: JSONValue]) throws -> [String] {
        guard result["isError"] == false, let value = result["structuredContent"] else { return [] }
        let tool = try #require(value.object?.keys.compactMap { marks[$0] }.first)
        return try faults(of: result, from: tool)
    }

    static func faults(of result: [String: JSONValue], from tool: String) throws -> [String] {
        let definition = try #require(AgentTools.definitions.first { $0["name"]?.string == tool })
        guard let form = definition["outputSchema"], result["isError"] == false else {
            return result["structuredContent"] == nil ? [] : ["\(tool): a value without a form"]
        }
        let value = try #require(result["structuredContent"])
        let text = try #require(result["content"]?.array?.first?["text"]?.string)
        guard try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) == JSONDecoder().decode(JSONValue.self, from: value.encoded()) else {
            return ["\(tool): the text and the value differ"]
        }
        return faults(of: value, in: form, at: tool)
    }

    static func faults(of value: JSONValue, in form: JSONValue, at place: String) -> [String] {
        if let choices = form["anyOf"]?.array {
            let found = choices.map { faults(of: value, in: $0, at: place) }
            return found.contains([]) ? [] : ["\(place): no choice fits"] + (found.last ?? [])
        }
        if let type = form["type"] {
            let names = type.array?.compactMap(\.string) ?? [type.string].compactMap(\.self)
            guard names.contains(name(of: value)) else { return ["\(place): \(name(of: value)) is not \(names)"] }
        }
        switch value {
        case .array(let items):
            guard let form = form["items"] else { return [] }
            return items.enumerated().flatMap { faults(of: $1, in: form, at: "\(place)[\($0)]") }
        case .object(let fields):
            guard let properties = form["properties"]?.object else { return [] }
            let missing = (form["required"]?.array ?? []).compactMap(\.string).filter { fields[$0] == nil }.map { "\(place): \($0) is missing" }
            return missing + fields.sorted { $0.key < $1.key }.flatMap { key, value in
                properties[key].map { faults(of: value, in: $0, at: "\(place).\(key)") } ?? ["\(place).\(key) is not described"]
            }
        default: return []
        }
    }

    private static func name(of value: JSONValue) -> String {
        switch value {
        case .null: "null"
        case .bool: "boolean"
        case .integer, .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}
