"""More of shoji's agent commands than agent_test.py covers: typing and keys (also
non-ASCII), scrolling, history, eval, wait, local files, screenshots and --offline.
Run: python3 -I tests/more_test.py [shoji]"""
import http.server, json, os, shutil, struct, subprocess, sys, tempfile, threading, functools, zlib, time

SHOJI = sys.argv[1] if len(sys.argv) > 1 else shutil.which("shoji")
HERE = os.path.dirname(os.path.abspath(__file__))
NAME = "more-%d" % os.getpid()
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=os.path.join(HERE, "fixtures"))
http.server.SimpleHTTPRequestHandler.log_message = lambda *a: None
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
threading.Thread(target=srv.serve_forever, daemon=True).start()
BASE = "http://127.0.0.1:%d/" % srv.server_address[1]

def ctl(*a, raw=False, name=NAME):
    r = subprocess.run([SHOJI, "ctl", "--name", name, *(["--json"] if raw else []), *a], capture_output=True, text=True, timeout=60)
    return json.loads(r.stdout) if raw else (r.stdout + r.stderr).strip()

def png_size(path):
    with open(path, "rb") as f:
        head = f.read(24)
    return struct.unpack(">II", head[16:24]) if head[:8] == b"\x89PNG\r\n\x1a\n" else (0, 0)

def png_pixel(path, x, y):
    """RGBA of one pixel (8-bit RGBA, non-interlaced PNGs, as shoji writes them)."""
    data = open(path, "rb").read()
    w, h = struct.unpack(">II", data[16:24])
    pos, idat = 8, b""
    while pos < len(data):
        n = struct.unpack(">I", data[pos:pos + 4])[0]
        kind = data[pos + 4:pos + 8]
        if kind == b"IDAT": idat += data[pos + 8:pos + 8 + n]
        pos += 12 + n
    raw, stride, prev, rows = zlib.decompress(idat), w * 4, bytearray(w * 4), []
    for r in range(y + 1):
        f, line = raw[r * (stride + 1)], bytearray(raw[r * (stride + 1) + 1:(r + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - 4] if i >= 4 else 0
            b, c = prev[i], prev[i - 4] if i >= 4 else 0
            if f == 1: line[i] = (line[i] + a) & 255
            elif f == 2: line[i] = (line[i] + b) & 255
            elif f == 3: line[i] = (line[i] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - c; pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        prev = line
    return tuple(prev[x * 4:x * 4 + 4])

failures = 0
def check(label, cond, detail=""):
    global failures
    print(("  ok  " if cond else "  FAIL") + "  " + label + ("" if cond else "\n        " + str(detail)[:400]))
    failures += 0 if cond else 1

tmp = tempfile.mkdtemp()
try:
    ctl("open", BASE + "app.html")
    ctl("click", "Full name")
    ctl("type", "Gracx")
    ctl("key", "Backspace")
    ctl("type", "e Hopper")
    v = ctl("eval", "document.querySelector('#fullname').value")
    check("type and Backspace into the focused field", v.strip('"') == "Grace Hopper", v)
    ctl("eval", "document.querySelector('#fullname').value = ''; 1")
    ctl("click", "Full name")
    ctl("type", "日本語 ok")
    v = ctl("eval", "document.querySelector('#fullname').value")
    check("type non-ASCII text (Japanese)", "日本語 ok" in v, v)
    ctl("key", "Tab")
    v = ctl("eval", "document.activeElement && document.activeElement.id")
    check("Tab moves the focus", v.strip('"') == "country", v)

    r = ctl("eval", "new Promise(r => setTimeout(() => r(6 * 7), 50))", raw=True)
    check("eval awaits a promise", r.get("result") == 42, r)
    r = ctl("eval", "nonexistent_thing.x", raw=True)
    check("eval reports exceptions", r.get("ok") is False and "nonexistent_thing" in r.get("error", ""), r)

    ctl("scroll", "top")
    r = ctl("scroll", "400", raw=True)
    check("scroll by pixels moves the page down", 300 <= (r.get("scrollY") or 0) <= 500, r)
    r = ctl("scroll", "bottom", raw=True)
    check("scroll bottom", (r.get("scrollY") or 0) > 1000, r)

    r = ctl("status", raw=True)
    check("status has url, title and viewport", r.get("url", "").endswith("app.html") and r.get("title") and r.get("viewport"), r)

    ctl("eval", "setTimeout(() => { const d = document.createElement('div'); d.id = 'late'; document.body.append(d); }, 500); 1")
    r = ctl("wait", "#late", raw=True)
    check("wait for a selector that appears later", r.get("ok") is True, r)

    # history
    page = os.path.join(tmp, "local page.html")
    with open(page, "w") as f:
        f.write("<title>Local</title><h1 style='background:#ff0000;margin:0;height:200px'>a local file</h1>")
    r = ctl("open", page, raw=True)
    check("open a local file (relative to the shell)", r.get("title") == "Local" and r.get("url", "").startswith("file://"), r)
    r = ctl("back", raw=True)
    check("back", r.get("url", "").endswith("app.html"), r)
    r = ctl("forward", raw=True)
    check("forward", r.get("title") == "Local", r)
    r = ctl("reload", raw=True)
    check("reload", r.get("title") == "Local", r)

    shot = os.path.join(tmp, "view.png")
    r = ctl("screenshot", shot, raw=True)
    w, h = png_size(shot)
    check("screenshot: a PNG of the view", r.get("ok") and (w, h) == (r.get("width"), r.get("height")) and w >= 800, (r, w, h))
    px = png_pixel(shot, 700, 150)       # right of the heading text
    check("screenshot: colours are right (red heading)", px[0] > 240 and px[1] < 20 and px[2] < 20 and px[3] == 255, px)
    retina = os.path.join(tmp, "retina.png")
    ctl("screenshot", retina, "--retina")
    check("screenshot --retina: twice the size", png_size(retina) == (2 * w, 2 * h), (png_size(retina), w, h))

    with open(os.path.join(tmp, "inner.html"), "w") as f:
        f.write("<script>console.log('hello from the frame')</script>")
    outer = os.path.join(tmp, "outer.html")
    with open(outer, "w") as f:
        f.write("<title>Outer</title><script>console.log('hello from the top')</script><iframe src='inner.html'></iframe>")
    ctl("open", outer)
    ctl("wait", "iframe")
    time.sleep(0.5)
    con = ctl("console")
    lines = con.splitlines()
    top = [l for l in lines if "hello from the top" in l]
    inner = [l for l in lines if "hello from the frame" in l]
    check("console from an iframe names the frame", inner and "in frame" in inner[0] and "inner.html" in inner[0], con)
    check("console from the page itself has no frame", top and "in frame" not in top[0], con)

    # keys for games: letters, Space, and keys held down (--down/--up), with the right event.code
    keys = os.path.join(tmp, "keys.html")
    with open(keys, "w") as f:
        f.write("<title>Keys</title><body style='height:2000px'><script>window.log = []; window.held = new Set();"
                "addEventListener('keydown', e => { log.push('down:' + e.key + ':' + e.code); held.add(e.code) });"
                "addEventListener('keyup', e => { log.push('up:' + e.key + ':' + e.code); held.delete(e.code) });</script>")
    ctl("open", keys)
    ctl("click", "10", "10")
    ctl("key", "w")
    v = ctl("eval", "log.join(' ')", raw=True).get("result")
    check("key w: a letter key (down and up, code KeyW)", v == "down:w:KeyW up:w:KeyW", v)
    ctl("eval", "log = []; 1")
    ctl("key", "Space")
    v = ctl("eval", "log.join('|')", raw=True).get("result")
    check("key Space", v == "down: :Space|up: :Space", v)
    ctl("eval", "log = []; 1")
    ctl("key", "w", "--down")
    ctl("key", "ArrowUp", "--down")
    time.sleep(0.3)
    v = ctl("eval", "[...held].sort().join(' ') + ' / ' + log.join(' ')", raw=True).get("result")
    check("key --down holds keys (two at once, no key up)", v == "ArrowUp KeyW / down:w:KeyW down:ArrowUp:ArrowUp", v)
    ctl("key", "w", "--up")
    v = ctl("eval", "[...held].join(' ')", raw=True).get("result")
    check("key --up lets one go, the other stays held", v == "ArrowUp", v)
    ctl("key", "ArrowUp", "--up")
    v = ctl("eval", "held.size", raw=True).get("result")
    check("key --up: nothing held", v == 0, v)
    r = ctl("key", "日本", "--down", raw=True)
    check("key --down: text that isn't one key is refused", r.get("ok") is False, r)

    # sound: headless starts muted
    r = ctl("status", raw=True)
    check("headless starts muted", r.get("muted") is True and "sound off" in ctl("status"), r)
    r = ctl("sound", "on", raw=True)
    check("sound on", r.get("muted") is False and ctl("status", raw=True).get("muted") is False, r)
    r = ctl("sound", "off", raw=True)
    check("sound off", r.get("muted") is True, r)

    blank = os.path.join(tmp, "blank.html")
    with open(blank, "w") as f:
        f.write("<title>Links</title><a href='%sapp.html' target='_blank'>new window</a>" % BASE)
    ctl("open", blank)
    ctl("click", "new window")
    r = ctl("status", raw=True)
    check("target=_blank opens in the same view", r.get("url", "").endswith("app.html"), r)
finally:
    ctl("quit")

# --sound: a browser started with sound on
SND = NAME + "-sound"
try:
    r = subprocess.run([SHOJI, "ctl", "--name", SND, "--sound", "--json", "status"], capture_output=True, text=True, timeout=60)
    check("ctl --sound starts a browser with sound on", json.loads(r.stdout or "{}").get("muted") is False, r.stdout + r.stderr)
finally:
    ctl("quit", name=SND)

# targets, options and eval on a page with a strict Content-Security-Policy
STRICT = NAME + "-strict"
def browsers(name):
    """How many headless browsers with this name are running."""
    want = ["--headless", "--name", name]
    if sys.platform.startswith("linux"):
        n = 0
        for pid in filter(str.isdigit, os.listdir("/proc")):
            try:
                with open("/proc/%s/cmdline" % pid, "rb") as f: args = f.read().decode(errors="replace").split("\0")
            except OSError: continue
            n += any(args[i:i + 3] == want for i in range(len(args)))
        return n
    out = subprocess.run(["ps", "-axo", "command"], capture_output=True, text=True).stdout
    return sum(1 for l in out.splitlines() if " ".join(want) + " " in l + " ")
try:
    page = os.path.join(tmp, "strict.html")
    with open(page, "w") as f:
        f.write("""<!doctype html><html><head><title>Post</title>
<meta http-equiv="Content-Security-Policy" content="script-src 'unsafe-inline'"></head><body>
<label>Title <input id="t"></label> <label>Body <textarea id="b"></textarea></label>
<button onclick="out.textContent = 'details clicked'">Details</button>
<details><summary>More</summary>inside</details><p id="out"></p></body></html>""")
    # several commands at once, none with a browser yet: they must end up sharing one
    ps = [subprocess.Popen([SHOJI, "ctl", "--name", STRICT, "open", page], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
          for _ in range(4)]
    outs = [p.communicate(timeout=60)[0] for p in ps]
    check("started at the same moment: every command is answered", all("Post" in o for o in outs), outs)
    time.sleep(3.5)                                   # the ones that lost the name give up within 3 s
    check("started at the same moment: one browser", browsers(STRICT) == 1, browsers(STRICT))

    r = ctl("fill", "Title", "My post", name=STRICT)
    check("a field called Title (not the <title> element)", r == 'filled textbox "Title" = "My post"', r)
    r = ctl("fill", "Body", "some text", name=STRICT)
    check("a field called Body (not <body>)", r == 'filled textbox "Body" = "some text"', r)
    r = ctl("click", "Details", name=STRICT)
    check("a button called Details (not <details>)", ctl("text", "#out", name=STRICT) == "details clicked", r)
    ctl("click", "summary", name=STRICT)
    v = ctl("eval", "document.querySelector('details').open", raw=True, name=STRICT)
    check("a tag name nothing is called is still a selector", v.get("result") is True, v)

    r = ctl("fill", "#t", "--draft", name=STRICT)
    check("a value that starts with --", r == 'filled textbox "Title" = "--draft"', r)
    ctl("click", "Body", name=STRICT)
    ctl("key", "End", name=STRICT)
    ctl("type", "--", ' -- --json "q" it\'s -v', name=STRICT)
    v = ctl("eval", "document.querySelector('#b').value", raw=True, name=STRICT).get("result")
    check("type: dashes and quotes arrive as typed; -- ends the options", v == 'some text -- --json "q" it\'s -v', v)
    r = subprocess.run([SHOJI, "ctl", "--name", STRICT, "type", "-v"], capture_output=True, text=True, timeout=60)
    check("-v after a command is its text, not --version", r.stdout.strip() == "ok", r.stdout + r.stderr)
    r = subprocess.run([SHOJI, "ctl", "--name", STRICT, "screenshot", "--ful"], capture_output=True, text=True, timeout=60)
    check("an option the command doesn't have is refused", r.returncode != 0 and "--ful" in r.stderr, r.stdout + r.stderr)

    v = ctl("eval", "1 + 1;", raw=True, name=STRICT)
    check("eval where the page's policy forbids eval(): an expression", v.get("result") == 2, v)
    v = ctl("eval", "await Promise.resolve(7) // a comment", raw=True, name=STRICT)
    check("eval under that policy: awaits", v.get("result") == 7, v)
    v = ctl("eval", "const a = 20; return a + 1", raw=True, name=STRICT)
    check("eval under that policy: statements with a return", v.get("result") == 21, v)
    v = ctl("eval", "nonexistent_thing.x", raw=True, name=STRICT)
    check("eval under that policy: exceptions", v.get("ok") is False and "nonexistent_thing" in v.get("error", ""), v)

    r = ctl("resize", "375", "812", name=STRICT)
    v = ctl("eval", "[innerWidth, innerHeight]", raw=True, name=STRICT).get("result")
    check("resize: the view becomes a phone's", r == "375 x 812" and v == [375, 812], (r, v))
    shot = os.path.join(tmp, "phone.png")
    ctl("screenshot", shot, name=STRICT)
    check("resize: screenshots follow", png_size(shot) == (375, 812), png_size(shot))

    # elements made to be clicked that have no role: <div> buttons and cards
    divs = os.path.join(tmp, "divs.html")
    with open(divs, "w") as f:
        f.write("""<!doctype html><title>Divs</title><style>.p { cursor: pointer }</style>
<div onclick="out.textContent = 'card'">Open card</div>
<div class="p" id="row"><span>Row <b>one</b></span></div>
<div class="p"><a href="#x">Inner link</a> and text</div>
<button class="p"><span class="p">Real button</span></button>
<label class="p">Name <input></label>
<pre tabindex="0">code block</pre><div class="p"></div><p id="out"></p>
<script>row.addEventListener('click', () => out.textContent = 'row')</script>""")
    ctl("open", divs, name=STRICT)
    lines = ctl("snapshot", raw=True, name=STRICT)["lines"]
    kinds = [l.split(" [")[0] for l in lines]
    check("snapshot lists what is made to be clicked, once each",
          kinds == ['clickable "Open card"', 'clickable "Row one"', 'link "Inner link"', 'button "Real button"', 'textbox "Name"'], lines)
    r = ctl("click", "Row one", name=STRICT)
    check("click a <div> by its text", ctl("text", "#out", name=STRICT) == "row", r)

    # scroll replies when the page has moved, and doesn't wait for a move that won't come
    inner = os.path.join(tmp, "inner.html")
    with open(inner, "w") as f:
        f.write("<title>Inner</title><body style='height:3000px;margin:0'><div id='s' style='position:fixed;inset:0;overflow:auto'>"
                "<div style='height:5000px'>inner</div></div>")
    ctl("open", inner, name=STRICT)
    r = ctl("scroll", "400", raw=True, name=STRICT)
    v = ctl("eval", "s.scrollTop", raw=True, name=STRICT).get("result")
    check("scroll: the wheel moves the scrolling element under it", 300 <= (v or 0) <= 500 and r.get("scrollY") == 0, (r, v))
    fixed = os.path.join(tmp, "fixed.html")
    with open(fixed, "w") as f:
        f.write("<title>Fixed</title><body style='height:3000px'><script>addEventListener('wheel', e => e.preventDefault(), {passive: false})</script>")
    ctl("open", fixed, name=STRICT)
    t = time.time()
    r = ctl("scroll", "400", raw=True, name=STRICT)
    check("scroll: a page that cancels the wheel is answered at once", r.get("scrollY") == 0 and time.time() - t < 3, (r, time.time() - t))

    # a client that leaves before its reply: the reply must not reach the next client
    import socket
    path = os.path.join(tempfile.gettempdir(), "shoji-%s.sock" % STRICT)
    a = socket.socket(socket.AF_UNIX); a.connect(path)
    a.sendall(b'{"cmd":"wait","selector":"#first-never","timeout":1}\n'); a.close()
    time.sleep(0.2)
    b = socket.socket(socket.AF_UNIX); b.connect(path); b.settimeout(10)
    b.sendall(b'{"cmd":"wait","selector":"#second-never","timeout":2.5}\n')
    got = b.recv(65536).decode(); b.close()
    check("a reply for a client that left doesn't go to the next one", "#second-never" in got, got)
    check("the browser outlives a client that left", ctl("status", raw=True, name=STRICT).get("ok") is True)

    # the page's process dies (a crash, or the system taking its memory back)
    def crash():
        c = socket.socket(socket.AF_UNIX); c.connect(path); c.settimeout(10)
        c.sendall(b'{"cmd":"crash"}\n'); c.recv(65536); c.close()
    def quick(*a):
        try:
            return subprocess.run([SHOJI, "ctl", "--name", STRICT, "--json"] + list(a), capture_output=True, text=True, timeout=15).stdout
        except subprocess.TimeoutExpired:
            return "(no answer in 15 s)"
    ctl("open", page, name=STRICT)
    ctl("fill", "Title", "typed before the crash", name=STRICT)
    slow = subprocess.Popen([SHOJI, "ctl", "--name", STRICT, "eval", "new Promise(r => setTimeout(() => r('late'), 8000))"],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(1)
    crash()
    try:
        out = slow.communicate(timeout=7)[0]
    except subprocess.TimeoutExpired:
        slow.kill(); out = "(still waiting)"
    check("crash: a command that was running is told", "crashed" in out, out)
    deadline = time.time() + 10
    while time.time() < deadline and '"title":"Post"' not in quick("status").replace('": "', '":"'): time.sleep(0.2)
    lines = quick("snapshot")
    check("crash: the page is loaded again and answers", "Details" in lines, lines)
    check("crash: the error log says so", "crashed" in quick("errors"), quick("errors"))
    crash(); time.sleep(0.5)
    r = quick("status")
    check("crash twice in a row: not reloaded again, status says why", "crashed again" in r, r)
    r = quick("snapshot")
    check("crash twice in a row: commands say there is no page", "crashed" in r and '"ok":false' in r.replace(" ", ""), r)
    r = ctl("reload", raw=True, name=STRICT)
    check("crash: reload brings the page back", r.get("title") == "Post" and "error" not in r, r)
finally:
    ctl("quit", name=STRICT)

# --offline: a separate browser started with the rules
OFF = NAME + "-offline"
try:
    page = os.path.join(tmp, "offline.html")
    with open(page, "w") as f:
        f.write("<title>Offline</title><img src='%sfixture.png'><link rel=stylesheet href='%sapp.css'>"
                "<script>fetch('%sdata.json').then(() => document.title = 'leaked', () => document.title = 'blocked')</script>"
                % (BASE, BASE, BASE))
    subprocess.run([SHOJI, "ctl", "--name", OFF, "--offline", "open", page], capture_output=True, text=True, timeout=60)
    t = ctl("eval", "document.title", name=OFF)
    check("--offline: the page loads, its fetch is blocked", t.strip('"') == "blocked", t)
    errs = ctl("errors", name=OFF)
    check("--offline: blocked requests show up in errors", "fixture.png" in errs or "data.json" in errs, errs)
    r = ctl("open", BASE + "app.html", raw=True, name=OFF)
    check("--offline: a remote page doesn't load", r.get("title") != "Account settings", r)
finally:
    ctl("quit", name=OFF)
    srv.shutdown()
    shutil.rmtree(tmp, ignore_errors=True)
print("\n%s" % ("all passed" if failures == 0 else "%d failed" % failures))
sys.exit(1 if failures else 0)
