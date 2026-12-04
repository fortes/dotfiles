// Shows what MPD is playing in macOS's Now Playing (Control Center, the lock
// screen, headphones) and sends media keys back to it. script/install_mpd_now_playing
// builds it into an app bundle, since Now Playing names the app that publishes,
// and runs it as a LaunchAgent.
//
// One connection waits in MPD's `idle` on a background thread; each remote
// command opens its own short connection. Remote commands only arrive through
// the main thread's run loop, so that runs NSApplication.

import AppKit
import MediaPlayer

let environment = ProcessInfo.processInfo.environment
let host = environment["MPD_HOST"] ?? "localhost"
let port = Int(environment["MPD_PORT"] ?? "") ?? 6600

func log(_ message: String) {
  FileHandle.standardError.write(Data("\(Date()) \(message)\n".utf8))
}

enum MPDError: Error {
  case connection(String)
  case ack(String)
}

// MPD's text protocol: a command per line, answered by `key: value` lines and
// then `OK`, or a single `ACK ...` line. Pictures come as `binary: <size>`
// followed by that many raw bytes.
final class MPD {
  private let input: InputStream
  private let output: OutputStream
  private var buffer = Data()

  init() throws {
    var input: InputStream?
    var output: OutputStream?
    Stream.getStreamsToHost(withName: host, port: port, inputStream: &input, outputStream: &output)
    guard let input, let output else { throw MPDError.connection("no streams for \(host):\(port)") }
    self.input = input
    self.output = output
    input.open()
    output.open()
    let greeting = try readLine()
    guard greeting.hasPrefix("OK MPD") else { throw MPDError.connection("unexpected greeting: \(greeting)") }
    // Pictures otherwise come 8 KB at a time, and MPD reopens the file over
    // the network for each chunk
    _ = try command("binarylimit 1048576")
  }

  deinit {
    input.close()
    output.close()
  }

  func command(_ line: String) throws -> (pairs: [(String, String)], binary: Data) {
    let bytes = Array((line + "\n").utf8)
    var written = 0
    while written < bytes.count {
      let n = bytes[written...].withUnsafeBufferPointer { output.write($0.baseAddress!, maxLength: $0.count) }
      if n <= 0 { throw MPDError.connection(output.streamError?.localizedDescription ?? "write failed") }
      written += n
    }
    var pairs: [(String, String)] = []
    var binary = Data()
    while true {
      let reply = try readLine()
      if reply == "OK" { return (pairs, binary) }
      if reply.hasPrefix("ACK ") { throw MPDError.ack(reply) }
      guard let separator = reply.range(of: ": ") else { continue }
      let key = String(reply[..<separator.lowerBound])
      let value = String(reply[separator.upperBound...])
      if key == "binary" {
        binary = try readBytes(Int(value) ?? 0)
        _ = try readLine()  // The newline after the bytes
      } else {
        pairs.append((key, value))
      }
    }
  }

  // Tags like artist can repeat, so join them
  func dictionary(_ line: String) throws -> [String: String] {
    Dictionary(try command(line).pairs, uniquingKeysWith: { "\($0), \($1)" })
  }

  // The file's embedded picture, else the cover file in its directory.
  // Either comes in chunks, asked for by offset
  func artwork(_ file: String) throws -> Data? {
    for name in ["readpicture", "albumart"] {
      var data = Data()
      do {
        while true {
          let reply = try command("\(name) \(quote(file)) \(data.count)")
          let size = Int(reply.pairs.first { $0.0 == "size" }?.1 ?? "") ?? 0
          data.append(reply.binary)
          if reply.binary.isEmpty || data.count >= size { break }
        }
      } catch MPDError.ack {
        continue
      }
      if !data.isEmpty { return data }
    }
    return nil
  }

  private func fill() throws {
    var chunk = [UInt8](repeating: 0, count: 65536)
    let n = input.read(&chunk, maxLength: chunk.count)
    if n <= 0 { throw MPDError.connection(input.streamError?.localizedDescription ?? "connection closed") }
    buffer.append(contentsOf: chunk[..<n])
  }

  private func readLine() throws -> String {
    while true {
      if let newline = buffer.firstIndex(of: 0x0A) {
        let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
        buffer = buffer[(newline + 1)...]
        return line
      }
      try fill()
    }
  }

  private func readBytes(_ count: Int) throws -> Data {
    while buffer.count < count { try fill() }
    let bytes = buffer.prefix(count)
    buffer = buffer.dropFirst(count)
    return Data(bytes)
  }
}

func quote(_ argument: String) -> String {
  let escaped = argument.replacingOccurrences(of: "\\", with: "\\\\")
    .replacingOccurrences(of: "\"", with: "\\\"")
  return "\"\(escaped)\""
}

// Must run on the main thread
func publish(status: [String: String], song: [String: String], art: NSImage?) {
  let center = MPNowPlayingInfoCenter.default()
  guard let file = song["file"] else {
    // An empty title would show the app's name, so clear it instead. Paused
    // rather than stopped keeps the media keys coming here
    center.nowPlayingInfo = nil
    center.playbackState = .paused
    return
  }
  let state = status["state"]
  var info: [String: Any] = [
    MPMediaItemPropertyTitle: song["Title"]
      ?? ((file as NSString).lastPathComponent as NSString).deletingPathExtension,
    MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
    // macOS works out the position from the rate and the elapsed time as of
    // this update, so nothing needs sending while it plays
    MPNowPlayingInfoPropertyPlaybackRate: state == "play" ? 1.0 : 0.0,
    MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(status["elapsed"] ?? "") ?? 0,
  ]
  info[MPMediaItemPropertyArtist] = song["Artist"]
  info[MPMediaItemPropertyAlbumTitle] = song["Album"]
  info[MPMediaItemPropertyPlaybackDuration] = Double(status["duration"] ?? song["duration"] ?? "")
  info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = Int(status["song"] ?? "")
  info[MPNowPlayingInfoPropertyPlaybackQueueCount] = Int(status["playlistlength"] ?? "")
  if let art {
    info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: art.size) { _ in art }
  }
  center.nowPlayingInfo = info
  center.playbackState = state == "play" ? .playing : state == "pause" ? .paused : .stopped
}

// Keeps the last album's art, so tracks after the first don't fetch it again
// Only the watch thread uses these
nonisolated(unsafe) var artKey: String?
nonisolated(unsafe) var art: NSImage?

func update(_ mpd: MPD) throws {
  let status = try mpd.dictionary("status")
  let song = try mpd.dictionary("currentsong")
  let key = song["Album"].map { "\(song["AlbumArtist"] ?? song["Artist"] ?? ""):\($0)" } ?? song["file"]
  let cached = key == artKey ? art : nil
  DispatchQueue.main.async { publish(status: status, song: song, art: cached) }
  guard let file = song["file"], key != artKey else { return }
  // Over the proxy database this can take a moment, so the title goes out
  // first. Changes in the meantime wait for the next `idle`
  art = try mpd.artwork(file).flatMap(NSImage.init(data:))
  artKey = key
  if let image = art {
    // Elapsed as of now: macOS counts from when it's published
    let status = try mpd.dictionary("status")
    DispatchQueue.main.async { publish(status: status, song: song, art: image) }
  }
}

func watch() {
  var lastError = ""
  while true {
    do {
      let mpd = try MPD()
      log("Connected to MPD at \(host):\(port)")
      lastError = ""
      while true {
        try update(mpd)
        _ = try mpd.command("idle player playlist")
      }
    } catch {
      // Retried every few seconds while MPD is down, so log only changes
      if "\(error)" != lastError {
        lastError = "\(error)"
        log("MPD: \(lastError)")
      }
      DispatchQueue.main.async { publish(status: [:], song: [:], art: nil) }
      Thread.sleep(forTimeInterval: 3)
    }
  }
}

let commands = DispatchQueue(label: "commands")

func send(_ build: @escaping (MPD) throws -> String) {
  commands.async {
    do {
      let mpd = try MPD()
      _ = try mpd.command(try build(mpd))
    } catch {
      log("Command failed: \(error)")
    }
  }
}

func handle(_ command: MPRemoteCommand, _ build: @escaping (MPD) throws -> String) {
  command.isEnabled = true
  command.addTarget { _ in
    send(build)
    return .success
  }
}

let remote = MPRemoteCommandCenter.shared()
// Plain `pause` toggles, but does nothing when stopped
handle(remote.togglePlayPauseCommand) { try $0.dictionary("status")["state"] == "play" ? "pause 1" : "play" }
handle(remote.playCommand) { _ in "play" }
handle(remote.pauseCommand) { _ in "pause 1" }
handle(remote.stopCommand) { _ in "stop" }
handle(remote.nextTrackCommand) { _ in "next" }
handle(remote.previousTrackCommand) { _ in "previous" }
remote.changePlaybackPositionCommand.isEnabled = true
remote.changePlaybackPositionCommand.addTarget { event in
  let position = (event as! MPChangePlaybackPositionCommandEvent).positionTime
  send { _ in "seekcur \(position)" }
  return .success
}

// Starting out as playing means MPD being paused shows as a change to paused,
// which lets the play key resume it
MPNowPlayingInfoCenter.default().playbackState = .playing

Thread.detachNewThread(watch)
NSApplication.shared.run()
