import Foundation
@testable import SailCore

/// Offline Responses events written for these tests. The production reader
/// sees real argument fragments, call boundaries, sequence numbers and IDs.
enum StreamFixture {
    static let single = #"{"after":"observe","sequence":false,"steps":[{"op":"click","at":[230,315]}]}"#
    static let edit = #"{"after":"observe","sequence":true,"steps":[{"op":"hotkey","chord":"cmd+f"},{"op":"type_text","text":"声帆，停止不是动作"},{"op":"hotkey","chord":"return"}]}"#
    static let series = (0..<12).map {
        #"{"after":"observe","sequence":false,"steps":[{"op":"click","at":[\#(70 + 65 * $0),320]}]}"#
    }
    static let tools: Set<String> = ["act", "draw"]
    static func events(_ arguments: [String], chunk: Int, order: [Int]? = nil) throws -> [String] {
        precondition(chunk > 0)
        typealias Map = [String: Any]
        var result = [String]()
        func send(_ type: String, _ payload: Map) throws {
            var packet = payload
            packet["type"] = type
            packet["sequence_number"] = result.count
            packet["response_id"] = "mock"
            result.append(String(decoding: try JSONSerialization.data(withJSONObject: packet, options: .sortedKeys),
                                 as: UTF8.self))
        }
        func item(_ i: Int, _ content: String) -> Map {
            ["id": "item\(i)", "type": "function_call", "call_id": "call\(i)", "name": "act", "arguments": content]
        }
        for i in order ?? Array(arguments.indices) {
            try send("response.output_item.added", ["output_index": i, "item": item(i, "")])
            var tail = arguments[i][...]
            while !tail.isEmpty {
                let fragment = tail.prefix(chunk)
                try send("response.function_call_arguments.delta", [
                    "item_id": "item\(i)", "output_index": i, "delta": String(fragment),
                ])
                tail = tail[fragment.endIndex...]
            }
            try send("response.output_item.done", ["output_index": i, "item": item(i, arguments[i])])
        }
        let output = arguments.indices.map { item($0, arguments[$0]) }
        try send("response.completed", ["response": ["id": "mock", "status": "completed", "output": output] as Map])
        return result
    }
}
