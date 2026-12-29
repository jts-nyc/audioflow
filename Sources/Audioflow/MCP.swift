import Foundation
import os

// Newline-delimited JSON-RPC over local stdio. No sockets or free-form file tools.
struct MCP {
  static let supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  private var initialized = false

  static var tools: [JSON] {
    Command.catalog.map { cmd in
      let fields = Dictionary(
        uniqueKeysWithValues: (cmd.required + cmd.optional).map { ($0.rawValue, $0.schema) })
      let schema: JSON = [
        "type": "object", "properties": fields, "required": cmd.required.map(\.rawValue),
        "additionalProperties": false,
      ]
      let flags: JSON = [
        "readOnlyHint": cmd.readOnly, "openWorldHint": false,
        "destructiveHint": ["stop", "meeting", "switch"].contains(cmd.name),
      ]
      return [
        "name": "audioflow_" + cmd.name, "description": cmd.description, "inputSchema": schema,
        "annotations": flags,
      ]
    } + Listening.tools
  }

  mutating func reply(_ line: String) async -> JSON? {
    var id: Any = NSNull()
    func error(_ code: Int, _ message: String) -> JSON {
      ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as JSON]
    }
    guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
      return error(-32700, "Parse error")
    }
    guard let req = object as? JSON, req["jsonrpc"] as? String == "2.0",
      let method = req["method"] as? String
    else {
      return error(-32600, "Invalid request")
    }
    guard let token = req["id"] else { return nil }
    let number = token as? NSNumber
    let integerID =
      number.map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0 as? Int != nil } ?? false
    guard token is String || integerID else {
      return error(-32600, "Invalid request id")
    }
    id = token
    let params = req["params"] as? JSON ?? [:]
    var result: JSON
    switch method {
    case "initialize":
      let requested = params["protocolVersion"] as? String ?? ""
      let chosen = Self.supported.contains(requested) ? requested : Self.supported[0]
      result = [
        "protocolVersion": chosen, "capabilities": ["tools": ["listChanged": false]],
        "serverInfo": ["name": "audioflow", "version": version],
      ]
      initialized = true
    case "ping": result = [:]
    case "tools/list" where initialized: result = ["tools": Self.tools]
    case "tools/call" where initialized:
      guard let name = params["name"] as? String,
        let args = (params["arguments"] ?? JSON()) as? JSON
      else { return error(-32602, "Invalid tool parameters") }
      do {
        if let tool = Listening.tools.first(where: { $0["name"] as? String == name }) {
          result = try await Task.detached(priority: .utility) {
            try Listening.call(tool, args: args)
          }.value
          return ["jsonrpc": "2.0", "id": id, "result": result]
        }
        guard let cmd = Command.catalog.first(where: { "audioflow_" + $0.name == name }) else {
          return error(-32602, "Unknown tool")
        }
        let value = try await cmd.perform(args, fromAgent: true)
        let failed = (value as? JSON)?["phase"] as? String == "failed"
        result = ["content": [["type": "text", "text": try string(value)]], "isError": failed]
      } catch {
        result = [
          "content": [["type": "text", "text": error.localizedDescription]], "isError": true,
        ]
      }
    default: return error(-32601, "Method unavailable")
    }
    return ["jsonrpc": "2.0", "id": id, "result": result]
  }

  mutating func serve() async throws {
    // One short audio operation per connection. Long listens must not block
    // status, stop or ping. Reject overlapping previews rather than queueing
    // stale relative windows or unbounded PCM allocations.
    let lane = OSAllocatedUnfairLock(initialState: false)
    var pending: Task<Void, Error>?
    let writer = NSLock()
    while let line = readLine() {
      if initialized,
        let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON,
        message["method"] as? String == "tools/call",
        let id = message["id"], let params = message["params"] as? JSON,
        let name = params["name"] as? String,
        name == "audioflow_sync"
          || Listening.tools.contains(where: { $0["name"] as? String == name })
      {
        let acquired = lane.withLock { busy -> Bool in
          if busy { return false }
          busy = true
          return true
        }
        guard acquired else {
          let busy: JSON = [
            "content": [
              ["type": "text", "text": "Audio operation in progress. Retry when it finishes."]
            ], "isError": true,
          ]
          try writer.withLock {
            try output(["jsonrpc": "2.0", "id": id, "result": busy] as JSON, pretty: false)
          }
          continue
        }
        let current = self
        try await pending?.value
        pending = Task.detached(priority: .utility) {
          var connection = current
          let response = await connection.reply(line)
          try writer.withLock {
            defer { lane.withLock { $0 = false } }
            if let response { try output(response, pretty: false) }
          }
        }
      } else if let response = await reply(line) {
        try writer.withLock { try output(response, pretty: false) }
      }
    }
    try await pending?.value
  }
}

func output(_ value: Any, pretty: Bool) throws {
  let bytes = Data((try string(value, pretty: pretty) + "\n").utf8)
  try FileHandle.standardOutput.write(contentsOf: bytes)
}
