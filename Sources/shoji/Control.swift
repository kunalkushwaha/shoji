// Commands: one JSON object per line, one JSON reply per line. Used by Neovim
// (over the job's stdin/stdout) and by agents (over a Unix socket, through
// `shoji ctl`). See README for the command list.
#if os(macOS)
import AppKit
import WebKit
#else
import Foundation
#endif

typealias Reply = ([String: Any]) -> Void

final class Controller {
  let browser: Browser
  weak var embed: EmbedDisplay?
  weak var headless: HeadlessDisplay?
  var lastCommand = Date()

  init(browser: Browser) { self.browser = browser }

  func handle(_ req: [String: Any], _ reply: @escaping Reply) {
    lastCommand = Date()
    let cmd = req["cmd"] as? String ?? ""
    let b = browser
    log("cmd \(req)")
    switch cmd {
    case "open":
      guard let url = req["url"] as? String else { return reply(err("open needs url")) }
      b.lastError = nil
      b.load(url)
      afterNavigation(req, reply)
    case "back": b.web.goBack(); afterNavigation(req, reply)
    case "forward": b.web.goForward(); afterNavigation(req, reply)
    case "reload": b.web.reload(); afterNavigation(req, reply)
    case "stop": b.web.stopLoading(); reply(["ok": true])
    case "crash": b.killPage(); reply(["ok": true])        // test hook: the page's process dies
    case "blur":
      evalJS("if (document.activeElement && document.activeElement.blur) document.activeElement.blur(); return true", reply) { _ in ["ok": true] }
    case "status": status(reply)
    case "text":
      let sel = req["selector"] as? String
      evalJS(sel == nil ? "return document.body ? document.body.innerText : ''"
                        : "const e = document.querySelector(\(jsString(sel!))); return e ? e.innerText : null", reply) { v in
        guard let s = v as? String else { return err("no element matches \(sel ?? "")") }
        return ["ok": true, "text": s]
      }
    case "html":
      let sel = req["selector"] as? String
      evalJS(sel == nil ? "return document.documentElement.outerHTML"
                        : "const e = document.querySelector(\(jsString(sel!))); return e ? e.outerHTML : null", reply) { v in
        guard let s = v as? String else { return err("no element matches \(sel ?? "")") }
        return ["ok": true, "html": s]
      }
    case "eval":
      guard let js = req["js"] as? String else { return reply(err("eval needs js")) }
      evalPage(js, reply)
    case "click":
      if let p = point(req) {
        b.click(x: p.x, y: p.y)
        settle(req) { reply(["ok": true, "x": p.x, "y": p.y]) }
        return
      }
      guard let target = req["target"] as? String ?? req["selector"] as? String else {
        return reply(err("click needs a target (e12, visible text, a CSS selector) or x/y"))
      }
      b.evalHelper("return __shoji.point(t)", ["t": target]) { v, e in
        guard let o = v as? [String: Any], let x = (o["x"] as? NSNumber)?.doubleValue, let y = (o["y"] as? NSNumber)?.doubleValue else {
          return reply(err(e ?? "can't find \(target)"))
        }
        var out: [String: Any] = ["ok": true, "what": o["what"] ?? "", "x": x, "y": y]
        if let covered = o["covered"] as? String {
          // something sits on top (a banner, an overlay): click the element itself by script
          out["covered"] = covered
          b.evalHelper("return __shoji.clickLast()") { _, _ in self.settle(req) { reply(out) } }
        } else {
          b.click(x: x, y: y)
          self.settle(req) { reply(out) }
        }
      }
    case "snapshot":
      let opts: [String: Any] = ["text": req["text"] as? Bool ?? false, "view": req["view"] as? Bool ?? false,
                                 "max": req["max"] as? Int ?? 400]
      b.evalHelper("return __shoji.snapshot(o)", ["o": opts]) { v, e in
        guard var o = v as? [String: Any] else { return reply(err(e ?? "snapshot failed")) }
        o["ok"] = true
        reply(o)
      }
    case "fill", "select":
      guard let target = req["target"] as? String, let value = req["value"] as? String else {
        return reply(err("\(cmd) needs a target and a value"))
      }
      b.evalHelper("return __shoji.\(cmd)(t, v)", ["t": target, "v": value]) { v, e in
        guard var o = v as? [String: Any] else { return reply(err(e ?? "\(cmd) failed")) }
        o["ok"] = true
        b.wake()
        self.settle(req) { reply(o) }
      }
    case "check", "uncheck":
      guard let target = req["target"] as? String else { return reply(err("\(cmd) needs a target")) }
      let want = cmd == "check"
      b.evalHelper("return __shoji.checked(t)", ["t": target]) { v, e in
        guard let isOn = v as? Bool else { return reply(err(e ?? "can't find \(target)")) }
        if isOn == want { return reply(["ok": true, "checked": isOn, "changed": false]) }
        self.handle(["cmd": "click", "target": target]) { r in
          b.evalHelper("return __shoji.checked(t)", ["t": target]) { v2, _ in
            var out = r
            out["checked"] = v2 as? Bool ?? want
            out["changed"] = true
            reply(out)
          }
        }
      }
    case "console", "errors", "network":
      let all = req["all"] as? Bool ?? false
      var entries = b.logEntries(all: all)
      switch cmd {
      case "console":
        entries = entries.filter { ["console", "error", "dialog"].contains($0["k"] as? String ?? "") || ($0["k"] as? String == "navigation" && all) }
        if let lv = req["level"] as? String { entries = entries.filter { ($0["level"] as? String ?? "error") == lv || $0["k"] as? String == "error" && lv == "error" } }
      case "errors":
        entries = entries.filter { e in
          let k = e["k"] as? String ?? ""
          if k == "error" { return true }
          if k == "console" { return e["level"] as? String == "error" }
          if k == "network" { return e["failed"] as? Bool == true || ((e["status"] as? NSNumber)?.intValue ?? 0) >= 400 }
          return false
        }
      default:
        entries = entries.filter { $0["k"] as? String == "network" }
        if req["failed"] as? Bool == true {
          entries = entries.filter { $0["failed"] as? Bool == true || (($0["status"] as? NSNumber)?.intValue ?? 0) >= 400 }
        }
      }
      if req["clear"] as? Bool == true { b.record(["k": "navigation", "url": "(cleared)"]) }
      reply(["ok": true, "entries": entries, "url": b.web.url?.absoluteString ?? ""])
    case "dialog":
      let action = (req["action"] as? String ?? "accept").lowercased()
      b.dialogAccept = action != "dismiss"
      b.dialogText = req["text"] as? String
      reply(["ok": true, "dialogs": b.dialogAccept ? "accept" + (b.dialogText.map { " with \"\($0)\"" } ?? "") : "dismiss"])
    case "mouse":
      guard let p = point(req) else { return reply(err("mouse needs x/y or col/row")) }
      let kinds: [String: MouseAction] = ["press": .press, "release": .release, "move": .move,
                                          "wheelup": .wheelUp, "wheeldown": .wheelDown]
      guard let a = kinds[(req["kind"] as? String ?? "").lowercased()] else { return reply(err("unknown mouse kind")) }
      b.mouse(a, x: p.x, y: p.y)
      reply(["ok": true])
    case "scroll":
      if let to = req["to"] as? String {
        evalJS("window.scrollTo(0, \(to == "top" ? "0" : "document.documentElement.scrollHeight")); return window.scrollY", reply) { v in
          ["ok": true, "scrollY": v ?? 0]
        }
        b.wake()
      } else {
        let pages = req["pages"] as? Double
        let dy = req["dy"] as? Double ?? (pages.map { $0 * b.web.bounds.height * 0.9 } ?? b.web.bounds.height * 0.9)
        // reply once the page has moved, not after a fixed moment: on a slow or
        // just-started machine the first wheel turn can take seconds to show in the
        // page's position, and the reply then said the page hadn't moved
        b.evalHelper("return __shoji.moves(dy)", ["dy": dy]) { v, _ in
          let before = Controller.numbers(v)
          b.scroll(by: dy)
          guard before.count == 5, before[3] == 0 else { return self.settle(req, 0.25) { self.status(reply) } }
          self.waitForScroll(before, until: Date().addingTimeInterval(6)) { self.status(reply) }
        }
      }
    case "type":
      guard let text = req["text"] as? String else { return reply(err("type needs text")) }
      // one key down and one up for each character (text that isn't ASCII is inserted whole)
      let events = text.unicodeScalars.allSatisfy({ $0.isASCII }) ? text.count * 2 : 0
      keys(events, { b.typeText(text) }) { self.settle(req) { reply(["ok": true]) } }
    case "key":
      guard let k = keyNamed(req["key"] as? String ?? "") else { return reply(err("unknown key \(req["key"] ?? "")")) }
      let phase: KeyPhase = ["down": .down, "up": .up][req["action"] as? String ?? ""] ?? .press
      var held = true
      keys(phase == .press ? 2 : 1, { held = b.key(k, phase: phase) }) {
        guard held else { return reply(err("can't hold \(req["key"] ?? "") down: one character or a named key")) }
        self.settle(req) { reply(["ok": true]) }
      }
    case "sound":
      b.muted = !(req["on"] as? Bool ?? true)
      reply(["ok": true, "muted": b.muted])
    case "resize":
      if let e = embed {
        e.cols = req["cols"] as? Int ?? e.cols
        e.rows = req["rows"] as? Int ?? e.rows
        e.cellWidth = req["cellWidth"] as? Double ?? e.cellWidth
        e.cellHeight = req["cellHeight"] as? Double ?? e.cellHeight
      } else if let h = headless {
        guard let w = req["width"] as? Double, let ht = req["height"] as? Double, w > 0, ht > 0 else {
          return reply(err("resize needs width and height"))
        }
        h.size = (Int(w * b.scale), Int(ht * b.scale))
      } else {
        return reply(err("this page is as large as its terminal: only a headless browser can be resized"))
      }
      b.resized()
      reply(["ok": true, "width": b.web.bounds.width, "height": b.web.bounds.height])
    case "screenshot":
      let path = req["path"] as? String ?? (NSTemporaryDirectory() + "shoji-\(Int(Date().timeIntervalSince1970)).png")
      if req["full"] as? Bool == true {
        b.screenshotFull(to: path, scale: req["scale"] as? Double ?? 1, reply)
      } else {
        b.screenshot(to: path, scale: req["scale"] as? Double ?? 1, reply)
      }
    case "wait":
      let timeout = req["timeout"] as? Double ?? 10
      if let sel = req["selector"] as? String {
        waitFor(selector: sel, until: Date().addingTimeInterval(timeout), reply)
      } else {
        waitForLoad(until: Date().addingTimeInterval(timeout)) { ok in
          ok ? self.status(reply) : reply(err("timed out waiting for the page to load"))
        }
      }
    case "quit":
      reply(["ok": true])
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { exit(0) }
    default:
      reply(err("unknown command \(cmd)"))
    }
  }

  // MARK: helpers

  /// A page position from x/y (CSS pixels) or col/row (Neovim cells).
  private func point(_ req: [String: Any]) -> (x: Double, y: Double)? {
    if let x = req["x"] as? Double, let y = req["y"] as? Double { return (x, y) }
    if let c = req["col"] as? Double, let r = req["row"] as? Double, let e = embed {
      return ((c + 0.5) * e.cellWidth / browser.scale, (r + 0.5) * e.cellHeight / browser.scale)
    }
    return nil
  }

  private func evalJS(_ js: String, _ reply: @escaping Reply, _ map: @escaping (Any?) -> [String: Any]) {
    browser.eval(js) { v, e in reply(e != nil ? err(e!) : map(v)) }
  }

  /// `ctl eval`: the last expression's value, awaiting promises. A page whose
  /// Content-Security-Policy forbids eval() refuses that before any of the code runs;
  /// the code then runs as a function body instead (which the policy doesn't cover):
  /// as one expression, or if it isn't one, as statements (their value: what they `return`).
  private func evalPage(_ js: String, _ reply: @escaping Reply) {
    let b = browser
    func done(_ v: Any?, _ e: String?) { reply(e != nil ? err(e!) : ["ok": true, "result": jsonSafe(v)]) }
    b.eval("return await eval(\(jsString(js)))") { v, e in
      guard let e = e, e.contains("EvalError"), e.contains("Content Security Policy") else { return done(v, e) }
      var expr = js.trimmingCharacters(in: .whitespacesAndNewlines)
      while expr.hasSuffix(";") { expr = String(expr.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
      b.eval("return (\n\(expr)\n)") { v, e in
        // a SyntaxError here is from reading the code, not running it: nothing has run yet
        guard let e = e, e.contains("SyntaxError") else { return done(v, e) }
        b.eval(js, done)
      }
    }
  }

  func status(_ reply: @escaping Reply) {
    let b = browser
    b.eval("return [window.scrollY, document.documentElement.scrollHeight, window.innerWidth, window.innerHeight]") { v, _ in
      let a = v as? [Any] ?? []
      var out: [String: Any] = ["ok": true, "url": b.web.url?.absoluteString ?? "", "title": b.web.title ?? "",
                                "loading": b.web.isLoading, "canGoBack": b.web.canGoBack, "canGoForward": b.web.canGoForward,
                                "muted": b.muted]
      if a.count == 4 { out["scrollY"] = a[0]; out["pageHeight"] = a[1]; out["viewport"] = [a[2], a[3]] }
      if let e = b.lastError { out["error"] = e }
      if let d = b.lastDialog { out["lastAlert"] = d }
      reply(out)
    }
  }

  /// After open/back/forward/reload: wait for the page (unless "wait": false).
  private func afterNavigation(_ req: [String: Any], _ reply: @escaping Reply) {
    if req["wait"] as? Bool == false { return reply(["ok": true]) }
    // give WebKit a moment to start loading before checking isLoading
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
      self.waitForLoad(until: Date().addingTimeInterval(req["timeout"] as? Double ?? 20)) { ok in
        ok ? self.status(reply) : reply(err("timed out loading"))
      }
    }
  }

  private func waitForLoad(until deadline: Date, _ done: @escaping (Bool) -> Void) {
    if !browser.web.isLoading {
      // let scripts and first paint settle
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done(true) }
    } else if Date() > deadline {
      done(false)
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.waitForLoad(until: deadline, done) }
    }
  }

  private func waitFor(selector: String, until deadline: Date, _ reply: @escaping Reply) {
    browser.eval("return !!document.querySelector(\(jsString(selector)))") { v, _ in
      if v as? Bool == true { return reply(["ok": true]) }
      if Date() > deadline { return reply(err("timed out waiting for \(selector)")) }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.waitFor(selector: selector, until: deadline, reply) }
    }
  }

  private static func numbers(_ v: Any?) -> [Double] {
    (v as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
  }

  /// After a wheel turn: done when something scrolled. When the page has taken the wheel
  /// event and nothing scrolls, done a moment later if nothing was going to (the window
  /// had no room to move, or the page cancelled the event); otherwise the scroll is still
  /// on its way, until the deadline.
  private func waitForScroll(_ before: [Double], until deadline: Date, wheelAt: Date? = nil, _ done: @escaping () -> Void) {
    browser.evalHelper("return __shoji.moves(0)") { v, _ in
      let now = Controller.numbers(v)
      guard now.count == 5, Date() < deadline else { return done() }
      if now[1] != before[1] { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: done) }
      var seen = wheelAt
      if now[0] != before[0] {
        seen = seen ?? Date()
        let nothingToCome = before[4] == 0 || now[2] != before[2]
        if nothingToCome && Date().timeIntervalSince(seen!) > 0.3 { return done() }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.waitForScroll(before, until: deadline, wheelAt: seen, done) }
    }
  }

  /// Send keys, and go on once the page has had them. WebKit hands key events to the page
  /// one at a time, so on a slow machine the last of a typed line can still be on its way
  /// when the next command reads the field. Done when the page has seen `events` more key
  /// events, when it is a new page, or when none has arrived for half a second (keys that
  /// went nowhere: nothing focused).
  private func keys(_ events: Int, _ send: @escaping () -> Void, _ done: @escaping () -> Void) {
    browser.evalHelper("return __shoji.keys") { v, _ in
      send()
      guard events > 0, let start = (v as? NSNumber)?.intValue else { return done() }
      self.waitForKeys(from: start, target: start + events, last: start, lastChange: Date(), until: Date().addingTimeInterval(5), done)
    }
  }

  private func waitForKeys(from start: Int, target: Int, last: Int, lastChange: Date, until deadline: Date, _ done: @escaping () -> Void) {
    browser.evalHelper("return __shoji.keys") { v, _ in
      guard let n = (v as? NSNumber)?.intValue, n >= start, n < target, Date() < deadline else { return done() }
      let changed = n != last ? Date() : lastChange
      if Date().timeIntervalSince(changed) > 0.5 { return done() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
        self.waitForKeys(from: start, target: target, last: n, lastChange: changed, until: deadline, done)
      }
    }
  }

  /// Let the page react (and a navigation start) before replying.
  private func settle(_ req: [String: Any], _ seconds: Double = 0.2, _ then: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      if self.browser.web.isLoading {
        self.waitForLoad(until: Date().addingTimeInterval(20)) { _ in then() }
      } else {
        then()
      }
    }
  }
}

func err(_ s: String) -> [String: Any] { ["ok": false, "error": s] }

func keyNamed(_ name: String) -> Key? {
  switch name.lowercased() {
  case "enter", "return": return .enter
  case "tab": return .tab
  case "backspace": return .backspace
  case "escape", "esc": return .escape
  case "delete": return .delete
  case "up", "arrowup": return .up
  case "down", "arrowdown": return .down
  case "left", "arrowleft": return .left
  case "right", "arrowright": return .right
  case "home": return .home
  case "end": return .end
  case "pageup": return .pageUp
  case "pagedown": return .pageDown
  case "space": return .text(" ")
  default: return name.count == 1 ? .text(name) : nil      // a letter, digit or symbol: "w", "W", "1", "?"
  }
}

/// A JavaScript string literal.
func jsString(_ s: String) -> String {
  let data = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed])
  let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
  return String(arr.dropFirst().dropLast())
}

/// JavaScript results as JSON-safe values.
func jsonSafe(_ v: Any?) -> Any {
  guard let v = v else { return NSNull() }
  if v is NSNull || v is String || v is NSNumber { return v }
  if let a = v as? [Any] { return a.map { jsonSafe($0) } }
  if let d = v as? [String: Any] { return d.mapValues { jsonSafe($0) } }
  return "\(v)"
}

// MARK: line transport

/// Reads JSON lines from a file descriptor (Neovim's stdin, or a socket).
final class LineReader {
  private var buffer: [UInt8] = []
  private let source: DispatchSourceRead
  init(fd: Int32, onLine: @escaping (String) -> Void, onClose: @escaping () -> Void) {
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    source.setEventHandler { [unowned self] in
      var chunk = [UInt8](repeating: 0, count: 65536)
      let n = read(fd, &chunk, chunk.count)
      if n <= 0 { self.source.cancel(); onClose(); return }
      self.buffer += chunk[0..<n]
      while let nl = self.buffer.firstIndex(of: 0x0a) {
        let line = String(decoding: self.buffer[..<nl], as: UTF8.self)
        self.buffer.removeSubrange(...nl)
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { onLine(line) }
      }
    }
    source.resume()
  }
}

func parseLine(_ line: String) -> [String: Any]? {
  (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
}

func jsonLine(_ obj: [String: Any]) -> Data {
  var d = (try? JSONSerialization.data(withJSONObject: jsonSafe(obj), options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
  d.append(0x0a)
  return d
}

/// One client of the control socket. A reply can come long after its command (a wait,
/// a slow page); by then the client may be gone and its descriptor's number may belong
/// to someone else, so replies go through here and stop when the connection closes.
private final class Connection {
  let fd: Int32
  private(set) var open = true
  init(fd: Int32) { self.fd = fd }

  func send(_ obj: [String: Any]) {
    guard open else { return }
    let d = jsonLine(obj)
    d.withUnsafeBytes { buf in
      var off = 0
      while off < buf.count {
        let n = write(fd, buf.baseAddress! + off, buf.count - off)
        if n <= 0 { break }
        off += n
      }
    }
  }

  func hangUp() {
    guard open else { return }
    open = false
    close(fd)
  }
}

/// The control socket: a Unix socket only this user can open.
final class ControlServer {
  let path: String
  private var listenSource: DispatchSourceRead?
  private var readers: [Int32: LineReader] = [:]
  let handler: ([String: Any], @escaping Reply) -> Void

  /// One server per socket path: a lock file (`<path>.lock`, flock) held while this
  /// process lives. Without it, browsers started at the same moment each took the
  /// socket from the one before, which then sat unreachable until its idle exit.
  /// `wait`: when someone else holds the lock but nothing answers on the socket yet
  /// (a browser still starting, or one on its way out), try again for a few seconds.
  static func claim(_ path: String, wait: Bool = false) -> Bool {
    if locks[path] != nil { return true }
    let fd = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    for attempt in 0..<30 {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 { locks[path] = fd; return true }
      if !wait { break }
      let c = connectSocket(path)
      if c >= 0 { close(c); break }               // a live browser has this name
      if attempt < 29 { usleep(100_000) }
    }
    close(fd)
    return false
  }
  private static var locks: [String: Int32] = [:]

  init(path: String, handler: @escaping ([String: Any], @escaping Reply) -> Void) {
    self.path = path
    self.handler = handler
  }

  func start() -> Bool {
    guard ControlServer.claim(path) else {
      log("control socket \(path): another shoji has this name")
      return false
    }
    signal(SIGPIPE, SIG_IGN)                       // a client that left mustn't take the browser with it
    unlink(path)                                  // a dead browser's socket
    let fd = socket(AF_UNIX, sockStream, 0)
    guard fd >= 0, var addr = unixAddress(path) else { return false }
    let ok = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard ok == 0, listen(fd, 16) == 0 else { close(fd); return false }
    chmod(path, 0o600)
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
    src.setEventHandler { [unowned self] in
      let c = accept(fd, nil, nil)
      guard c >= 0 else { return }
      let conn = Connection(fd: c)
      self.readers[c] = LineReader(fd: c, onLine: { [unowned self] line in
        guard let req = parseLine(line) else { return conn.send(["ok": false, "error": "not JSON"]) }
        self.handler(req) { r in conn.send(r) }
      }, onClose: { [unowned self] in
        conn.hangUp()
        self.readers[c] = nil
      })
    }
    src.resume()
    listenSource = src
    return true
  }
}

/// SOCK_STREAM is an enum in Glibc and an Int32 on Darwin.
#if os(Linux)
let sockStream = Int32(SOCK_STREAM.rawValue)
#else
let sockStream = SOCK_STREAM
#endif

func unixAddress(_ path: String) -> sockaddr_un? {
  var addr = sockaddr_un()
  addr.sun_family = sa_family_t(AF_UNIX)
  let bytes = Array(path.utf8)
  guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
  withUnsafeMutableBytes(of: &addr.sun_path) { buf in
    for (i, b) in bytes.enumerated() { buf[i] = b }
    buf[bytes.count] = 0
  }
  return addr
}

func socketPath(name: String) -> String {
  NSTemporaryDirectory() + "shoji-\(name).sock"
}
