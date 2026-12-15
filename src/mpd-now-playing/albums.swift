// The album picker: opening the app (Play Albums in Spotlight or Raycast)
// shows a search of the beets library that mpd-sync copies, like play-albums
// in the terminal. Enter replaces MPD's queue with the selected album and
// plays it; ⌘↵ adds it to the end.
//
// An app without a menu bar gets no ⌘A, ⌘C, ⌘V or ⌘X for free, so the
// panel's key handling covers those too.

import AppKit
import Carbon.HIToolbox  // Key codes
import ImageIO

@MainActor let picker = AlbumPicker()

// The LaunchAgent's copy is already running, so opening the app reopens it
final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
    picker.show()
    return false
  }
}

struct Failure: Error, CustomStringConvertible {
  let description: String
}

func describe(_ error: Error) -> String {
  switch error {
  // ACK [50@1] {add} No such directory
  case MPDError.ack(let line):
    return "MPD:" + (line.split(separator: "}", maxSplits: 1).last ?? Substring(line))
  case MPDError.connection(let message):
    return "MPD: \(message)"
  case let failure as Failure:
    return failure.description
  default:
    return error.localizedDescription
  }
}

// A LaunchAgent gets neither Homebrew's PATH nor the BEETSDIR that ~/.profile
// sets for the MPD setup
let beetsDirectory = ProcessInfo.processInfo.environment["BEETSDIR"] ?? "\(NSHomeDirectory())/.mpd/beets"

// beet's output, or the last line it printed when it fails: beets prints
// unrelated OMP warnings before its errors
func beet(_ arguments: [String]) throws -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
  process.arguments = ["beet"] + arguments
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin")"
  env["BEETSDIR"] = beetsDirectory
  process.environment = env
  let output = Pipe()
  let errors = Pipe()
  process.standardOutput = output
  process.standardError = errors
  try process.run()
  // Both at once, since beet stalls when either pipe fills
  var errorData = Data()
  let errorsRead = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    errorData = errors.fileHandleForReading.readDataToEndOfFile()
    errorsRead.signal()
  }
  let data = output.fileHandleForReading.readDataToEndOfFile()
  errorsRead.wait()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    let lastLine = String(decoding: errorData, as: UTF8.self).split(separator: "\n").last
    throw Failure(description: lastLine.map(String.init) ?? "beet failed")
  }
  return String(decoding: data, as: UTF8.self)
}

// Where beets keeps its music, looked up once. It's MPD's music directory on
// the server, so MPD names files relative to it
let musicDirectory = Result { () throws -> String in
  let prefix = "directory: "
  guard let line = try beet(["config", "--defaults"]).split(separator: "\n").first(where: { $0.hasPrefix(prefix) })
  else { throw Failure(description: "beets' config has no directory") }
  // Expands `~` and drops a trailing slash
  return (String(line.dropFirst(prefix.count)) as NSString).standardizingPath
}

func mpdPath(_ path: String) throws -> String {
  let directory = try musicDirectory.get()
  return path.hasPrefix(directory + "/") ? String(path.dropFirst(directory.count + 1)) : path
}

struct Album {
  let id, year, artist, title, genres, artPath: String
}

// The same sort and default list as play-albums
func searchAlbums(_ query: String) throws -> [Album] {
  // Any beet command creates a missing library, and mpd-sync then sees the
  // empty one as current
  guard FileManager.default.fileExists(atPath: "\(beetsDirectory)/library.db") else {
    throw Failure(description: "No beets library; run mpd-sync")
  }
  // Split on spaces outside double quotes, so artist:"beth gibbons" stays one
  // term. Single quotes stay literal, since album names are full of them.
  // bareasc's `#` makes plain words ignore accents, so bjork finds Björk.
  // Fields, negations (`^`), sorts (`year-`) and `#` terms stay as typed
  let terms = query.matches(of: #/(?:[^\s"]+|"[^"]*")+/#)
    .map { $0.output.replacingOccurrences(of: "\"", with: "") }
    .filter { !$0.isEmpty }
    .map { term in
      term.contains(":") || "-^#".contains(term.first!) || "+-".contains(term.last!) ? term : "#\(term)"
    }
  // Artist, then newest first; the default list is newest additions first
  let sort = terms.isEmpty ? ["added-"] : ["albumartist+", "original_year-"]
  let format = "--format=$id\t$original_year\t$albumartist\t$album\t$genres\t$artpath"
  let output = try beet(
    ["--plugins", "bareasc", "ls", "--album", format] + sort + (terms.isEmpty ? ["added:-4w.."] : terms))
  return output.split(separator: "\n").compactMap { line in
    let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
    guard fields.count == 6 else { return nil }
    return Album(
      id: fields[0], year: fields[1], artist: fields[2], title: fields[3], genres: fields[4], artPath: fields[5])
  }
}

func addAlbum(_ album: Album, replace: Bool) throws {
  let paths = try beet(["ls", "--path", "disc+", "track+", "album_id:\(album.id)"])
    .split(separator: "\n")
    .map { try mpdPath(String($0)) }
  guard !paths.isEmpty else { throw Failure(description: "No songs found") }
  // One command list, so a song MPD doesn't have stops it before it plays
  let commands = (replace ? ["clear"] : []) + paths.map { "add \(quote($0))" } + (replace ? ["play 0"] : [])
  _ = try MPD().command((["command_list_begin"] + commands + ["command_list_end"]).joined(separator: "\n"))
}

// Points, in the list
let coverSize = 38

// The album's cover, decoded at row size rather than kept whole. MPD's
// albumart looks for a cover next to whichever file it's given, and beets'
// artpath is one. No cover is nil; errors are for MPD trouble
func loadCover(_ album: Album) throws -> NSImage? {
  guard !album.artPath.isEmpty,
    let data = try MPD().artwork(try mpdPath(album.artPath), from: ["albumart"]),
    let source = CGImageSourceCreateWithData(data as CFData, nil),
    let image = CGImageSourceCreateThumbnailAtIndex(
      source, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 2 * coverSize,
      ] as CFDictionary)
  else { return nil }
  return NSImage(cgImage: image, size: .zero)
}

// Borderless panels don't take typing unless they say so. Nonactivating, it
// takes it whether or not opening the app activated it, like Spotlight
final class Panel: NSPanel {
  override var canBecomeKey: Bool { true }
}

// Selected rows in the accent color, as in Spotlight, even though typing
// stays in the search field
final class RowView: NSTableRowView {
  override var isEmphasized: Bool {
    get { true }
    set {}
  }
}

@MainActor
final class AlbumPicker: NSObject, NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource,
  NSTableViewDelegate
{
  private let panel = Panel(
    contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
  private let field = NSTextField()
  private let spinner = NSProgressIndicator()
  private let table = NSTableView()
  private let footer = NSTextField(labelWithString: "")
  private let hint = "↵ Play     ⌘↵ Add to Queue     esc Close"
  private var albums: [Album] = []
  private var searching = false
  private var searchAgain = false
  // What the list shows results for
  private var shownQuery: String?
  private var adding = false
  private let covers = NSCache<NSString, NSImage>()
  // Loading or waiting to; covers the cache dropped load again when shown
  private var coversLoading = Set<String>()
  // A few at once, since each comes from the server a chunk at a time
  private let coverQueue = OperationQueue()

  override init() {
    super.init()
    covers.countLimit = 500
    coverQueue.maxConcurrentOperationCount = 4

    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    // Opens in whichever Space is current, full-screen apps' too
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    // Hidden on losing focus instead (appDidResignActive, windowDidResignKey),
    // which also covers opening without activating
    panel.hidesOnDeactivate = false
    panel.delegate = self
    NotificationCenter.default.addObserver(
      self, selector: #selector(appDidResignActive), name: NSApplication.didResignActiveNotification, object: nil)

    let glass = NSGlassEffectView()
    glass.cornerRadius = 26
    panel.contentView = glass
    let content = NSView(frame: glass.bounds)
    content.autoresizingMask = [.width, .height]
    glass.contentView = content

    let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
    icon.symbolConfiguration = .init(pointSize: 20, weight: .medium)
    icon.contentTintColor = .secondaryLabelColor
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = .systemFont(ofSize: 22)
    field.placeholderString = "Search albums, or year:2025 genre:rock"
    field.delegate = self
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    let separator = NSBox()
    separator.boxType = .separator

    table.addTableColumn(NSTableColumn(identifier: AlbumCell.identifier))
    table.headerView = nil
    table.style = .inset
    table.rowHeight = 52
    table.backgroundColor = .clear
    // Clicks select rows but leave typing in the search field
    table.refusesFirstResponder = true
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.doubleAction = #selector(doubleClicked)
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.automaticallyAdjustsContentInsets = false

    footer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    footer.lineBreakMode = .byTruncatingTail
    // Long errors truncate rather than widen the panel
    footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    showMessage(hint)

    for view in [icon, field, spinner, separator, scroll, footer] {
      view.translatesAutoresizingMaskIntoConstraints = false
      content.addSubview(view)
    }
    NSLayoutConstraint.activate([
      icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
      icon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
      field.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
      field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
      spinner.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
      spinner.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
      spinner.centerYAnchor.constraint(equalTo: field.centerYAnchor),
      separator.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 16),
      separator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
      separator.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
      scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 6),
      scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 4),
      scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -4),
      footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
      footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
      footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
      footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
    ])

    _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.panel, self.handle(event) else { return event }
      return nil
    }
  }

  func show() {
    // A hidden app's windows stay hidden
    NSApp.unhide(nil)
    // Near the top of the screen with the mouse, like Spotlight
    let mouse = NSEvent.mouseLocation
    if !panel.isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
      let area = screen.visibleFrame
      let size = panel.frame.size
      panel.setFrameOrigin(
        NSPoint(x: area.midX - size.width / 2, y: max(area.minY, area.minY + area.height * 0.8 - size.height)))
    }
    panel.makeKeyAndOrderFront(nil)
    // Typing replaces the last search, which runs again for fresh results
    field.selectText(nil)
    search()
  }

  // Opening the app activated it, so hiding hands focus back to the app you
  // were in. Not when it's inactive, where hiding would activate another
  private func close() {
    panel.orderOut(nil)
    if NSApp.isActive {
      NSApp.hide(nil)
    }
  }

  // Clicking another app moves focus there
  @objc private func appDidResignActive() {
    panel.orderOut(nil)
  }

  // Panels like Raycast's take focus without deactivating this app. Staying
  // open means focus comes back here when they close, rather than to an app
  // with no windows
  func windowDidResignKey(_: Notification) {
    if !NSApp.isActive {
      panel.orderOut(nil)
    }
  }

  private func handle(_ event: NSEvent) -> Bool {
    // Return and arrows confirm or pick in input methods and the accent popup
    if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true {
      return false
    }
    let command = event.modifierFlags.contains(.command)
    switch Int(event.keyCode) {
    case kVK_Escape:
      close()
    case kVK_Return, kVK_ANSI_KeypadEnter:
      add(replace: !command)
    case kVK_UpArrow:
      select(table.selectedRow - 1)
    case kVK_DownArrow:
      select(table.selectedRow + 1)
    default:
      let actions = [
        "a": #selector(NSText.selectAll(_:)), "c": #selector(NSText.copy(_:)),
        "v": #selector(NSText.paste(_:)), "x": #selector(NSText.cut(_:)),
      ]
      guard command, let action = actions[event.charactersIgnoringModifiers ?? ""] else { return false }
      NSApp.sendAction(action, to: nil, from: nil)
    }
    return true
  }

  private func select(_ row: Int) {
    guard !albums.isEmpty else { return }
    let row = min(max(row, 0), albums.count - 1)
    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  private func showMessage(_ text: String, error: Bool = false) {
    footer.stringValue = text
    footer.textColor = error ? .systemRed : .tertiaryLabelColor
  }

  private func updateSpinner() {
    if searching || adding {
      spinner.startAnimation(nil)
    } else {
      spinner.stopAnimation(nil)
    }
  }

  // Searches once typing pauses
  func controlTextDidChange(_: Notification) {
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(search), object: nil)
    perform(#selector(search), with: nil, afterDelay: 0.25)
  }

  // beet takes a second or so to start, so a search typed while one runs
  // waits for it rather than racing it
  @objc private func search() {
    if searching {
      searchAgain = true
      return
    }
    searching = true
    updateSpinner()
    let query = field.stringValue
    DispatchQueue.global().async {
      let result = Result { try searchAlbums(query) }
      DispatchQueue.main.async {
        self.searching = false
        if self.searchAgain {
          self.searchAgain = false
          self.search()
          return
        }
        self.updateSpinner()
        self.show(result, for: query)
      }
    }
  }

  private func show(_ result: Result<[Album], Error>, for query: String) {
    // Opening the picker refreshes the last search, which mustn't move the
    // selection out from under arrow keys pressed meanwhile
    let selected =
      query == shownQuery && albums.indices.contains(table.selectedRow) ? albums[table.selectedRow].id : nil
    shownQuery = query
    switch result {
    case .success(let found):
      albums = found
      showMessage(found.isEmpty ? "No albums found" : hint)
    case .failure(let error):
      // Half-typed queries fail, so this happens while typing
      albums = []
      showMessage(describe(error), error: true)
    }
    table.reloadData()
    select(albums.firstIndex { $0.id == selected } ?? 0)
  }

  private func add(replace: Bool) {
    guard !adding, albums.indices.contains(table.selectedRow) else { return }
    let album = albums[table.selectedRow]
    adding = true
    updateSpinner()
    showMessage("\(replace ? "Playing" : "Adding") \(album.title)…")
    DispatchQueue.global().async {
      let result = Result { try addAlbum(album, replace: replace) }
      DispatchQueue.main.async {
        self.adding = false
        self.updateSpinner()
        switch result {
        case .success:
          self.close()
          self.showMessage(self.hint)
        case .failure(let error):
          log("Couldn't add \(album.artist) - \(album.title): \(error)")
          self.showMessage("Couldn't add \(album.title): \(describe(error))", error: true)
        }
      }
    }
  }

  @objc private func doubleClicked() {
    if table.clickedRow >= 0 {
      add(replace: true)
    }
  }

  private func visibleRows() -> Range<Int> {
    panel.isVisible ? Range(table.rows(in: table.visibleRect)) ?? 0..<0 : 0..<0
  }

  // Covers load as their rows come into view, and stay cached
  private func cover(for album: Album) -> NSImage? {
    if let image = covers.object(forKey: album.id as NSString) {
      return image
    }
    guard coversLoading.insert(album.id).inserted else { return nil }
    coverQueue.addOperation {
      // Rows scrolled past while this waited can wait until they're back
      let wanted = DispatchQueue.main.sync {
        MainActor.assumeIsolated { self.visibleRows().contains { self.albums[$0].id == album.id } }
      }
      let result = wanted ? Result(catching: { try loadCover(album) }) : nil
      DispatchQueue.main.async {
        self.coversLoading.remove(album.id)
        guard case .success(let image?) = result else { return }
        self.covers.setObject(image, forKey: album.id as NSString)
        for row in self.visibleRows() where self.albums[row].id == album.id {
          (self.table.view(atColumn: 0, row: row, makeIfNecessary: false) as? AlbumCell)?.showCover(image)
        }
      }
    }
    return nil
  }

  func numberOfRows(in _: NSTableView) -> Int {
    albums.count
  }

  func tableView(_: NSTableView, rowViewForRow _: Int) -> NSTableRowView? {
    RowView()
  }

  func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
    let cell = tableView.makeView(withIdentifier: AlbumCell.identifier, owner: nil) as? AlbumCell ?? AlbumCell()
    cell.show(albums[row], cover: cover(for: albums[row]))
    return cell
  }
}

final class AlbumCell: NSTableCellView {
  static let identifier = NSUserInterfaceItemIdentifier("album")
  private let cover = NSImageView()
  private let title = NSTextField(labelWithString: "")
  private let artist = NSTextField(labelWithString: "")
  private let details = NSTextField(labelWithString: "")
  private let placeholder = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)!
    .withSymbolConfiguration(.init(pointSize: 15, weight: .regular))

  init() {
    super.init(frame: .zero)
    identifier = Self.identifier
    cover.wantsLayer = true
    cover.layer?.cornerRadius = 6
    cover.layer?.masksToBounds = true
    title.font = .systemFont(ofSize: 14, weight: .medium)
    artist.font = .systemFont(ofSize: 12)
    details.font = .systemFont(ofSize: 12)
    details.alignment = .right
    for view in [cover, title, artist, details] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    for label in [title, artist, details] {
      label.lineBreakMode = .byTruncatingTail
    }
    updateColors()
    // Long names truncate first, then the genres; below 500 so the window's
    // size wins over all of them
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    artist.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    details.setContentCompressionResistancePriority(.init(490), for: .horizontal)
    let size = CGFloat(coverSize)
    NSLayoutConstraint.activate([
      cover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
      cover.centerYAnchor.constraint(equalTo: centerYAnchor),
      cover.widthAnchor.constraint(equalToConstant: size),
      cover.heightAnchor.constraint(equalToConstant: size),
      title.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12),
      title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
      artist.leadingAnchor.constraint(equalTo: title.leadingAnchor),
      artist.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),
      details.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
      details.leadingAnchor.constraint(greaterThanOrEqualTo: artist.trailingAnchor, constant: 12),
      details.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      details.centerYAnchor.constraint(equalTo: centerYAnchor),
      details.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
    ])
  }

  required init?(coder: NSCoder) {
    fatalError("Only made in code")
  }

  override var backgroundStyle: NSView.BackgroundStyle {
    didSet { updateColors() }
  }

  // White on the accent color when selected
  private func updateColors() {
    let selected = backgroundStyle == .emphasized
    title.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
    artist.textColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor
    details.textColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .tertiaryLabelColor
    cover.contentTintColor = selected ? .alternateSelectedControlTextColor : .tertiaryLabelColor
  }

  func show(_ album: Album, cover image: NSImage?) {
    title.stringValue = album.title
    artist.stringValue = album.artist
    // beets' year is 0 when it doesn't know
    details.stringValue = [album.genres, album.year == "0" ? "" : album.year]
      .filter { !$0.isEmpty }
      .joined(separator: " · ")
    showCover(image)
  }

  func showCover(_ image: NSImage?) {
    cover.image = image ?? placeholder
    cover.imageScaling = image == nil ? .scaleNone : .scaleProportionallyUpOrDown
    cover.layer?.backgroundColor = image == nil ? NSColor.quaternaryLabelColor.cgColor : nil
  }
}
