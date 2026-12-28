import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
umask(0o077)
func abortCLI(_ error: Error) -> Never {
  FileHandle.standardError.write(Data(("Audioflow: " + error.localizedDescription + "\n").utf8))
  exit(1)
}

if arguments.first == "_worker", arguments.count == 2 {
  do {
    try Worker(Job.load(arguments[1])).run()
    exit(0)
  } catch { abortCLI(error) }
}
if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
  print(CLI.usage)
  exit(0)
}

Task.detached {
  do {
    if arguments == ["mcp"] {
      var server = MCP()
      try await server.serve()
    } else {
      let value = try await CLI.run(arguments)
      try output(value, pretty: true)
      if (value as? JSON)?["phase"] as? String == "failed" { exit(1) }
    }
    exit(0)
  } catch { abortCLI(error) }
}
dispatchMain()
