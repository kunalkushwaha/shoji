// shoji: a WebKit browser drawn in a kitty-graphics terminal (Ghostty, kitty, WezTerm).
//
//   shoji <url | file> [--offline] [--name N]       browse in this terminal
//   shoji --headless [url] [--offline] [--name N]    no display: driven by `shoji ctl`
//   shoji --embed --image-id ID [--offline] [url]    inside Neovim (JSON lines on stdin/stdout)
//   shoji ctl [--name N] [--offline] [--json] <command> [args]
//
// Terminal keys: Ctrl+L address · Ctrl+R reload · Ctrl+B back · Ctrl+N forward · Ctrl+Q quit.
// --offline blocks every request that isn't a local file. Nothing is stored.
#if os(macOS)
import AppKit
import WebKit
#else
import Foundation
import CShojiWPE
#endif

let argv = Array(CommandLine.arguments.dropFirst())

func fail(_ s: String) -> Never {
  FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
  exit(1)
}

// MARK: arguments

/// The command line, read once. An option counts only where it means something:
/// after a ctl command, only that command's own options and the ones every ctl
/// command takes; anything else there is the command's text (`ctl fill e2 "--draft"`,
/// `ctl type -v`). `--` ends the options: `ctl type -- --json`.
struct Arguments {
  var flags: Set<String> = []
  var options: [String: String] = [:]
  var positional: [String] = []
  /// "--something" shoji doesn't know, kept as text (the caller decides if that's an error).
  var unknown: [String] = []

  /// Options that take a value (`--name N` or `--name=N`).
  static let valued: Set<String> = ["--name", "--image-id", "--size", "--idle-exit", "--exit-after", "--level", "--max", "--timeout"]
  static let modes: Set<String> = ["--headless", "--embed", "--control", "--offline", "--sound", "--name", "--image-id",
                                   "--size", "--idle-exit", "--exit-after", "--help", "--version"]
  /// What every ctl command takes.
  static let ctlCommon: Set<String> = ["--name", "--offline", "--sound", "--json"]
  static let ctlOwn: [String: Set<String>] = [
    "snapshot": ["--text", "--view", "--max"],
    "console": ["--all", "--clear", "--level"], "errors": ["--all", "--clear"], "network": ["--all", "--clear", "--failed"],
    "key": ["--down", "--up"], "screenshot": ["--retina", "--full"], "status": ["--no-start"],
    "wait": ["--timeout"], "open": ["--timeout"], "back": ["--timeout"], "forward": ["--timeout"], "reload": ["--timeout"],
  ]

  init(_ argv: [String]) {
    let ctl = argv.first == "ctl"
    var i = 0, optionsEnded = false
    while i < argv.count {
      let a = argv[i]
      i += 1
      if optionsEnded { positional.append(a); continue }
      if a == "--" { optionsEnded = true; continue }
      let command = ctl && positional.count >= 2 ? positional[1] : nil      // the ctl command, once it's been read
      if (a == "-h" || a == "-v") && command == nil { flags.insert(a == "-h" ? "--help" : "--version"); continue }
      guard a.hasPrefix("--") else { positional.append(a); continue }
      let key = a.split(separator: "=", maxSplits: 1).first.map(String.init) ?? a
      let known: Set<String>
      if let c = command { known = Arguments.ctlCommon.union(Arguments.ctlOwn[c] ?? []) }
      else if ctl { known = Arguments.ctlCommon.union(["--help", "--version"]) }
      else { known = Arguments.modes }
      guard known.contains(key) else { unknown.append(a); positional.append(a); continue }
      if !Arguments.valued.contains(key) { flags.insert(key); continue }
      if a.count > key.count { options[key] = String(a.dropFirst(key.count + 1)) }
      else if i < argv.count { options[key] = argv[i]; i += 1 }
    }
  }
}

let arguments = Arguments(argv)
func flag(_ name: String) -> Bool { arguments.flags.contains(name) }
func option(_ name: String) -> String? { arguments.options[name] }

let version = "0.3.1"
if flag("--version") { print("shoji \(version)"); exit(0) }
if flag("--help") {
  print("""
  shoji \(version) — a WebKit browser in your terminal (kitty graphics: Ghostty, kitty, WezTerm)

    shoji <url | file> [--offline]              browse in this terminal
    shoji ctl <command> [args]                  drive a headless browser (for agents)
    shoji --headless [url] [--offline] [--sound]  the headless browser itself (muted unless --sound)
    shoji --embed --image-id ID [url]           inside Neovim (JSON lines on stdin/stdout)

  ctl commands: open, snapshot, click, fill, select, check, uncheck, type, key, scroll,
                text, html, eval, screenshot [--full], console, errors, network, dialog,
                wait, resize <w> <h>, status, back, forward, reload, sound on|off, quit
                key <name|char> [--down|--up]: hold keys down (games)
  options:      --offline  block every non-local request · --name N  separate browsers
                --json     raw replies (ctl) · --  ends the options: ctl type -- --json

  Keys (terminal): Ctrl+L address · Ctrl+R reload · Ctrl+B/N back/forward · Ctrl+Q quit
  """)
  exit(0)
}

let name = option("--name") ?? "default"
let offline = flag("--offline")

if argv.first == "ctl" {
  runControlClient(Array(arguments.positional.dropFirst()))   // never returns
}
if let u = arguments.unknown.first { fail("unknown option \(u) (shoji --help)") }

// MARK: browser modes

atexit { cleanupFrameFiles() }

#if os(macOS)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)   // no Dock icon, never steals focus
#endif
var keep: [AnyObject] = []             // keeps sources and readers alive
var sources: [DispatchSourceProtocol] = []

/// --offline: block everything, then allow local files and inline data.
let offlineRulesJSON = """
  [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
   {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}},
   {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
   {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
   {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
  """

#if os(macOS)
func compileOfflineRules(_ done: @escaping (WKContentRuleList?) -> Void) {
  guard offline else { return done(nil) }
  let rules = offlineRulesJSON
  WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "shoji-offline-v1",
                                                          encodedContentRuleList: rules) { list, error in
    guard let list = list else { fail("offline rules failed: \(String(describing: error))") }
    done(list)
  }
}
#endif

func onSignals(_ sigs: [Int32], _ handler: @escaping () -> Void) {
  for sig in sigs {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler(handler: handler)
    s.resume()
    sources.append(s)
  }
}

/// Also serve the control socket (agents can drive a visible browser too).
func serveControl(_ c: Controller) {
  let server = ControlServer(path: socketPath(name: name)) { req, reply in c.handle(req, reply) }
  if server.start() { keep.append(server) }
}

let target = arguments.positional.first

if flag("--headless") {
  // MARK: headless, for agents
  let size = (option("--size") ?? "1280x800").split(separator: "x").compactMap { Double($0) }
  #if os(macOS)
  let scale = Double(NSScreen.main?.backingScaleFactor ?? 2)
  #else
  let scale = 1.0                       // headless WPE draws at one device pixel per CSS pixel
  #endif
  let display = HeadlessDisplay(width: Int((size.first ?? 1280) * scale), height: Int((size.last ?? 800) * scale))
  // one browser per name: when several `shoji ctl` start one at the same moment, the
  // first keeps going and the others leave it to it
  if !ControlServer.claim(socketPath(name: name), wait: true) { exit(0) }
  compileOfflineRules { rules in
    let b = Browser(display: display, offline: offline, rules: rules)
    b.muted = !flag("--sound")            // nobody is listening to a headless browser
    let c = Controller(browser: b)
    c.headless = display
    keep += [b, c]
    serveControl(c)
    if let t = target { b.load(t) }
    // quit when unused, so an agent's browser doesn't linger in memory
    let idle = Double(option("--idle-exit") ?? "30") ?? 30
    #if os(macOS)
    Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
      if Date().timeIntervalSince(c.lastCommand) > idle * 60 { unlink(socketPath(name: name)); exit(0) }
    }
    #else
    let idleTimer = DispatchSource.makeTimerSource(queue: .main)
    idleTimer.schedule(deadline: .now() + 30, repeating: 30)
    idleTimer.setEventHandler {
      if Date().timeIntervalSince(c.lastCommand) > idle * 60 { unlink(socketPath(name: name)); exit(0) }
    }
    idleTimer.resume()
    sources.append(idleTimer)
    #endif
    onSignals([SIGINT, SIGTERM, SIGHUP]) { unlink(socketPath(name: name)); exit(0) }
  }
} else if flag("--embed") {
  // MARK: inside Neovim
  guard let id = option("--image-id").flatMap(Int.init) else { fail("--embed needs --image-id") }
  let display = EmbedDisplay(imageId: id)
  compileOfflineRules { rules in
    let b = Browser(display: display, offline: offline, rules: rules)
    let c = Controller(browser: b)
    c.embed = display
    keep += [b, c]
    let reader = LineReader(fd: 0, onLine: { line in
      guard let req = parseLine(line) else { return }
      c.handle(req) { r in
        var out = r
        if let id = req["id"] { out["id"] = id }
        Output.event(["reply": out])
      }
    }, onClose: {
      Output.event(["ui": display.image.deleteCommand()])
      exit(0)                                   // Neovim closed the job
    })
    keep.append(reader)
    // agents can drive the page you're looking at: shoji ctl --name <name> …
    if option("--name") != nil { serveControl(c) }
    if let t = target { b.load(t) }
    Output.event(["ready": true])
    onSignals([SIGINT, SIGTERM, SIGHUP]) { exit(0) }
  }
} else {
  // MARK: in this terminal
  guard let term = Terminal() else { fail("shoji needs a terminal") }
  let display = TerminalDisplay(term: term)
  display.offline = offline
  // test hook: --exit-after=SECONDS quits on its own
  let exitAfter = option("--exit-after").flatMap(Double.init)
  compileOfflineRules { rules in
    term.enter()
    display.probe()
    let b = Browser(display: display, offline: offline, rules: rules)
    display.browser = b
    let c = Controller(browser: b)
    keep += [b, c]
    if flag("--control") { serveControl(c) }
    display.drawBar()
    if let t = target { b.load(t) }
    if let s = exitAfter { DispatchQueue.main.asyncAfter(deadline: .now() + s) { display.quit() } }

    var parser = InputParser()
    let input = DispatchSource.makeReadSource(fileDescriptor: term.fd, queue: .main)
    var escapeWait: DispatchWorkItem?
    input.setEventHandler {
      var buf = [UInt8](repeating: 0, count: 65536)
      let n = read(term.fd, &buf, buf.count)
      if n <= 0 { return }
      escapeWait?.cancel()
      escapeWait = nil
      for ev in parser.feed(Array(buf[0..<n])) { display.handle(ev) }
      if parser.escapePending {
        // the Escape key, unless the rest of a sequence follows within a moment
        let wait = DispatchWorkItem { for ev in parser.flushEscape() { display.handle(ev) } }
        escapeWait = wait
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: wait)
      }
    }
    input.resume()
    sources.append(input)

    signal(SIGWINCH, SIG_IGN)
    let winch = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
    winch.setEventHandler { display.resized() }
    winch.resume()
    sources.append(winch)
    onSignals([SIGINT, SIGTERM, SIGHUP]) { display.quit() }
  }
}
#if os(macOS)
app.run()
#else
shoji_loop_run()
#endif
