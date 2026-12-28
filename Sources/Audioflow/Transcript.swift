import AVFoundation
import Foundation
import Speech

struct Cue: Codable {
  let start: Double
  let end: Double
  let source: String
  let text: String

  static func timestamp(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return String(
      format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
  }
  var line: String { "[\(Self.timestamp(start))] \(source): \(text)" }
  var vtt: String {
    let safe = (source + ": " + text).replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    return "\(Self.timestamp(start)) --> \(Self.timestamp(end))\n\(safe)\n\n"
  }
}

enum SpeechFiles {
  static let unsupported = Failure(
    "Local transcription requires macOS 26 or newer and supported hardware.")

  @available(macOS 26, *)
  static func module(_ language: String, install: Bool) async throws -> SpeechTranscriber {
    guard SpeechTranscriber.isAvailable,
      let locale = await SpeechTranscriber.supportedLocale(
        equivalentTo: Locale(identifier: language))
    else { throw Failure("Speech recognition unavailable for this Mac or locale.") }
    let module = SpeechTranscriber(locale: locale, preset: .transcription)
    if await AssetInventory.status(forModules: [module]) != .installed {
      guard install else {
        throw Failure("Missing speech model. Run audioflow install-model \(locale.identifier).")
      }
      if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
        try await request.downloadAndInstall()
      }
      guard await AssetInventory.status(forModules: [module]) == .installed else {
        throw Failure("The speech model is not ready yet.")
      }
    }
    return module
  }

  static func process(_ files: [(URL, Double)], folder: URL, language: String) async throws -> JSON
  {
    guard #available(macOS 26, *) else { throw unsupported }
    var cues: [Cue] = []
    for (url, offset) in files {
      let module = try await module(language, install: false)
      let analyzer = SpeechAnalyzer(modules: [module])
      let file = try AVAudioFile(forReading: url)
      let source = url.deletingPathExtension().lastPathComponent
      try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
      for try await segment in module.results {
        let text = String(segment.text.characters).split(whereSeparator: { $0.isWhitespace })
          .joined(separator: " ")
        let start = segment.range.start.seconds
        let end = segment.range.end.seconds
        guard !text.isEmpty, start.isFinite, end.isFinite, end > start else { continue }
        cues.append(Cue(start: start + offset, end: end + offset, source: source, text: text))
      }
    }
    guard !cues.isEmpty else {
      throw Failure("No speech detected. Check the input and transcription language.")
    }
    return try export(cues, folder: folder)
  }

  static func export(_ cues: [Cue], folder: URL) throws -> JSON {
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let sorted = cues.sorted { $0.start < $1.start }
    let text = sorted.map(\.line).joined(separator: "\n") + "\n"
    let captions = "WEBVTT\n\n" + sorted.map(\.vtt).joined()
    try JSONEncoder().encode(sorted).write(
      to: folder.appendingPathComponent("transcript.json"), options: .atomic)
    try captions.write(
      to: folder.appendingPathComponent("transcript.vtt"), atomically: true, encoding: .utf8)
    try text.write(
      to: folder.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
    return ["folder": folder.path, "segments": sorted.count, "characters": text.count]
  }

  static func page(folder: URL, offset: Int) throws -> JSON {
    let text = try String(
      contentsOf: folder.appendingPathComponent("transcript.txt"), encoding: .utf8)
    guard offset >= 0, offset <= text.count else { throw Failure("Invalid transcript offset.") }
    let page = String(text.dropFirst(offset).prefix(8000))
    var result: JSON = ["text": page]
    if offset + page.count < text.count { result["nextOffset"] = offset + page.count }
    return result
  }
}
