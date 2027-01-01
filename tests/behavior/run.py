#!/usr/bin/env python3
"""The behavior test: a program served with hotreload.DevServer and run in node, edited as
it runs, and its builds. It checks the rules for statics:

- every static is kept, whatever its class; one whose first value was edited resets to
  the new one, with a message; one marked @:resetOnHotReload resets on every reload, said
  nothing about; a new one starts from its first value;
- a static whose type changed and first value didn't is kept when it's still the same
  kind of value (Int to Float), and resets when not (Int to String), with a message;
- a (default, null) static with no first value, set by the main class, is kept;
- a computed static property, (get, never), builds and reads its getter (it has no value to keep);
- the main class's statics are kept;
- a completion made in the reloaded code before a reload (a lambda calling a function by
  name), held by the main class, reaches the new code after it;
- @:hot, deprecated, is warned about; a method passed as a value is not;
- a class whose statics have no type written builds before the classes it uses, as
  without hotreload: another class's build macro that needs its own to have run first
  isn't run early;
- hotreload-hx's own classes are never the project's, even with its src/ among the
  project's class paths: not warned about;
- the DevServer's status tells, right after a save, whether it runs, and the errors if it doesn't;
- the first save of a session compiles what was saved, not the whole program again;
- the DevServer shows a build's warnings as the build finishes, not when it stops;
- a library in the project's own repository (.haxelib/, haxelib newrepo), inside its
  directory, isn't the project's: its code isn't warned about, nor its directory watched;
- the DevServer builds from its hxml as it is now: a class path added to an hxml the
  build names (or one it names) while it runs is built with, and watched;
- the DevServer told to watch a directory outside the project (--watch), a library's,
  says so, and an edit there is built;
- a listener added before a reload as a bound method (addEventListener(CLICK, onClick))
  or a static function, where the reload's walk doesn't reach it, runs the new code after
  it, and the new code can remove it;
- a `dynamic` static function the program replaced, the standard library's haxe.Log.trace
  or its own (with a static function, whose edits it then runs), keeps the program's function
  across a reload; one it left alone is the new code's;
- an enum constant with no arguments is the same object across a reload, its index the new
  code's: one a closure holds still matches its case and equals the new code's constant,
  with constructors put before it; a moved constructor with arguments is said;
- an abstract's statics are kept like a class's; a reload hook that throws is reported
  and the reload completes; a bundle that fails to load is dropped, the running code
  unchanged; reloads go on after each;
- an enum-keyed map still finds its keys after its enum's constructors are reordered, and
  a native Map's keys and a native Set's items are walked;
- a web worker started from the hot bundle takes on the new code with the page (in
  headless Chromium, when there is one);
- a page's loop that an error in a frame ended goes on after the reload that fixes it, as one
  loop; one that had asked for its next frame already isn't doubled, and one the page
  cancelled, or a frame asked for once, isn't started again (in headless Chromium, when there
  is one);
- --cross-origin-isolated sends COOP and COEP only when given, and the page is then isolated
  (in headless Chromium, when there is one);
- tools/tls-proxy.js, a sidecar found through {hotreload} and pointed at {port}, serves the
  build over HTTPS, refuses the server's local-only endpoints, and stops with the server
  (when openssl is there to make its certificate);
- an edit a reload cannot bring in is said: main, a closure, a constructor, a field
  initializer and a renamed field;
- an edit inside a `while` loop in main is said to be in that loop, with what to do; one
  inside a `for` loop there (setup) is said as an edit to main;
- classes that import each other's statics (`import B.*` in A and `import A.*` in B) build
  hot, and a field whose first value is a bare enum abstract value or such a static's call
  starts from it on an object a reload carries over, also when the reload that added the
  field failed to load and its class's module is the compilation server's from then;
- built through a compilation server, from its cache, into an output directory that isn't
  there yet, the program builds without false warnings;
- a hot build's macros load none of eval's threads or libuv (haxe.Timer brings them in), which
  a compiler without libuv, one running in a page, may not have.

    python3 tests/behavior/run.py

It exits with 1 when something differs from what's expected.
"""
import json, os, re, shutil, socket, subprocess, sys, time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "matrix"))
from drive import Program, edit, install, save

LOGS = os.path.join(HERE, "logs")
OUTSIDE = os.path.join(HERE, "src", "Outside.hx")

# outside=<count>,<tag>,<n>,<list.length>: the main class sets them to 5,t,5,1, and no
# reload edits them, so they're kept
EXPECTED = {
    "v1": "report v1 kept=5 doubled=10 tuned=5 widened=3 label=7 mode=5 cache=5 service=on outside=5,t,5,1 main=5 loaded=v1:7",
    "v2": "report v2 kept=5 doubled=10 tuned=2 widened=3 label=seven mode=null cache=1 added=42 service=on outside=5,t,5,1 main=5 loaded=v2:8",
    # the completion v2 made reaches v3's onLoaded
    "v3": "report v3 kept=5 doubled=10 tuned=2 widened=3 label=seven mode=null cache=1 added=42 service=on outside=5,t,5,1 main=5 loaded=v3:8",
    "statics": [
        'hotreload: static: game.State.label reset (initial value changed: 7 to "seven")',
        "hotreload: static: game.State.mode reset (type changed: Int to String)",
        "hotreload: static: game.State.tuned reset (initial value changed: 1 to 2)",
        "hotreload: static: game.State.widened kept (type changed: Int to Float)",
    ],
}


def fresh_sources():
    """src/game/ as v1 has it, and Outside.hx as it was"""
    shutil.rmtree(os.path.join(HERE, "src", "game"), ignore_errors=True)
    install(os.path.join(HERE, "v1"), os.path.join(HERE, "src"))
    if " // edited" in open(OUTSIDE).read():
        edit(OUTSIDE, " // edited", "")


def scenario(p, logs):
    """the edits: what the program said of each. `logs`: everything written (the
    program's, and the DevServer's)"""
    result = {}
    result["v1"] = p.wait(r"^report v1")
    install(os.path.join(HERE, "v2"), os.path.join(HERE, "src"))
    result["v2"] = p.wait(r"^report v2", timeout=120)
    install(os.path.join(HERE, "v3"), os.path.join(HERE, "src"))
    result["v3"] = p.wait(r"^report v3", timeout=120)
    result["statics"] = sorted(set(l.strip() for log in logs for l in open(log) if "hotreload: static:" in l))
    return result


def program():
    print("\n== the program, edited as it runs")
    fresh_sources()
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server_log = os.path.join(LOGS, "js-server.log")
    server = Program(HERE, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"], server_log)
    p = None
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            sys.exit("the DevServer didn't start")
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        log = os.path.join(LOGS, "js.log")
        p = Program(HERE, ["node", "out/js/main.js"], log, env=env)
        return scenario(p, [log, server_log])
    finally:
        if p:
            p.stop()
        server.stop()
        fresh_sources()


def warnings():
    """the warn/ program's build: what the compiler warned about, one line per use of a
    method as a value"""
    print("\n== warnings")
    os.makedirs(os.path.join(HERE, "out", "warn"), exist_ok=True)
    output = ["--js", "out/warn/main.js"]
    # (One line per message, as Haxe 4 prints them by default: Haxe 5 prints them over several.)
    r = subprocess.run(["haxe", "-cp", "warn", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload", "-D", "message.reporting=classic",
                        "--no-output"] + output,
                       cwd=HERE, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("the warn/ build failed:\n" + r.stderr)
    lines = sorted(l.strip() for l in r.stderr.splitlines() if "Warning" in l and "hotreload:" in l)
    for l in lines:
        print("    | " + l)
    return lines


def order():
    """the order/ program's build: the errors it failed with, or none"""
    print("\n== build order")
    os.makedirs(os.path.join(HERE, "out", "order"), exist_ok=True)
    output = ["--js", "out/order/main.js"]
    r = subprocess.run(["haxe", "-cp", "order", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload", "--no-output"] + output,
                       cwd=HERE, capture_output=True, text=True)
    errors = [l.strip() for l in r.stderr.splitlines() if "Warning" not in l] if r.returncode != 0 else []
    for l in errors:
        print("    | " + l)
    return errors


def own():
    """the order/ program built from the repository's root with -cp src, which makes
    hotreload-hx's src/ one of the project's class paths: the hotreload warnings about its
    own files (there should be none), or the errors it failed with"""
    print("\n== hotreload-hx's src/ as a project class path")
    root = os.path.normpath(os.path.join(HERE, "..", ".."))
    output = ["--js", "tests/behavior/out/own/main.js"]
    r = subprocess.run(["haxe", "-cp", "src", "-cp", "tests/behavior/order", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload",
                        "--no-output"] + output, cwd=root, capture_output=True, text=True)
    if r.returncode != 0:
        lines = [l.strip() for l in r.stderr.splitlines() if "Warning" not in l]
    else:
        lines = [l.strip() for l in r.stderr.splitlines() if "hotreload:" in l and "src/hotreload/" in l]
    for l in lines:
        print("    | " + l)
    return lines


def macro_loads():
    """the order/ program's hot build, verbose: the files of eval's threads and libuv that the
    compiler read, or the errors it failed with. They are eval's alone, so only macro code
    brings them in. haxe.Timer does, even for stamp(), and eval's Thread makes an event loop
    with libuv as it loads"""
    print("\n== what the macros load")
    output = ["--js", "out/order/main.js"]
    r = subprocess.run(["haxe", "-v", "-cp", "order", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload", "-D", "hotreload_times",
                        "--no-output"] + output, cwd=HERE, capture_output=True, text=True)
    if r.returncode != 0:
        lines = [l.strip() for l in r.stderr.splitlines() if "Warning" not in l]
    else:
        parsed = [l.strip().replace("\\", "/") for l in (r.stdout + r.stderr).splitlines() if l.startswith("Parsed ")]
        if not parsed:
            lines = ["the verbose build named no file it parsed"]
        else:
            lines = sorted(set(l[l.index("/std/") + 5:] for l in parsed if "/eval/_std/sys/thread/" in l or "/eval/luv/" in l))
    for l in lines:
        print("    | " + l)
    return lines


def local_repo():
    """localrepo/ built as a project with its own repository (.haxelib/, as haxelib newrepo
    makes it), hotreload-hx in it as haxelib dev puts it, and localrepo/lib/ installed in it
    as locallib: what's wrong, if anything (the library's directory among the project's,
    a hotreload warning, or the build failing)"""
    print("\n== a library in the project's own repository")
    work = os.path.join(HERE, "out", "localrepo")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "localrepo", "src"), os.path.join(work, "src"))
    repo = os.path.join(work, ".haxelib")
    os.makedirs(os.path.join(repo, "hotreload-hx"))
    with open(os.path.join(repo, "hotreload-hx", ".dev"), "w") as f:
        f.write(os.path.normpath(os.path.join(HERE, "..", "..")))
    shutil.copytree(os.path.join(HERE, "localrepo", "lib"), os.path.join(repo, "locallib", "1,0,0"))
    with open(os.path.join(repo, "locallib", ".current"), "w") as f:
        f.write("1.0.0")
    config = os.path.join(work, "config.json")
    output = ["--js", "out/main.js"]
    r = subprocess.run(["haxe", "-cp", "src", "-lib", "locallib", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload",
                        "-D", f"hotreload_config={config}"] + output, cwd=work, capture_output=True, text=True)
    wrong = []
    if r.returncode != 0:
        wrong = [l.strip() for l in r.stderr.splitlines() if "Warning" not in l]
    else:
        wrong = [l.strip() for l in r.stderr.splitlines() if "hotreload:" in l]
        dirs = json.load(open(config))["dirs"]
        print("    | the project's directories: " + ", ".join(os.path.relpath(d, work) for d in dirs))
        wrong += [f"{d} is among the project's directories" for d in dirs if ".haxelib" in d]
    for l in wrong:
        print("    | " + l)
    return wrong


def dev_output():
    """the DevServer building warn/: whether the build's warnings came before it said it
    was serving (they're the build's), not after it stopped"""
    print("\n== the DevServer's build output, as it builds")
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    log = os.path.join(LOGS, "dev-output.log")
    server = Program(HERE, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port),
                            "-cp", "warn", "--main", "Main", "--js", "out/warn/dev/main.js"], log)
    warned = False
    try:
        import time
        deadline = time.time() + 120
        while time.time() < deadline:
            lines = server.lines()
            for l in lines:
                print("    | " + l)
                if "@:hot is deprecated" in l:
                    warned = True
            if any("hotreload: ready" in l for l in lines):
                return warned
            time.sleep(0.02)
        print("    !! timed out waiting for hotreload: ready")
        return False
    finally:
        server.stop()


def dev_relist():
    """the DevServer building a copy of relist/, while a class path is added to its
    common.hxml and then used: whether that build worked, and the new path is watched"""
    print("\n== the DevServer's build, with an hxml edited as it runs")
    work = os.path.join(HERE, "out", "relist")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "relist"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-relist.log"))
    try:
        if not server.wait(r"hotreload: ready", timeout=120):
            return False
        edit(os.path.join(work, "common.hxml"), "-cp src", "-cp src\n-cp extra")
        if not server.wait(r"hotreload: build: (done|failed)", timeout=60):
            return False
        if "hotreload: watch: including src/, extra/" not in open(server.log).read():
            print("    !! extra/ isn't watched")
            return False
        edit(os.path.join(work, "src", "Use.hx"), '"v1"', 'Extra.hi()')
        return (server.wait(r"hotreload: build: (done|failed)", timeout=60) or "").startswith("hotreload: build: done")
    finally:
        server.stop()


def dev_watch():
    """a copy of watch/: the DevServer building app/, which uses ../lib, a library outside
    it, told to watch it too (--watch ../lib): whether it said so, and an edit to the
    library was built"""
    print("\n== a library's directory watched too, not the project's")
    work = os.path.join(HERE, "out", "watch")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "watch"), work)
    app = os.path.join(work, "app")
    lib = os.path.join(work, "lib")
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(app, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "--watch", "../lib",
                           "build.hxml"], os.path.join(LOGS, "dev-watch.log"))
    try:
        if not server.wait(r"hotreload: ready", timeout=120):
            return False
        if "hotreload: watch: including src/, ../lib/" not in open(server.log).read():
            print("    !! ../lib/ isn't said to be watched")
            return False
        edit(os.path.join(lib, "Lib.hx"), '"v1"', '"v2"')
        return (server.wait(r"hotreload: build: (done|failed)", timeout=60) or "").startswith("hotreload: build: done")
    finally:
        server.stop()


def dev_bind():
    """a copy of bind/ served and run in node, listeners added before a reload as a bound
    method (OpenFL's addEventListener(CLICK, onClick)) and a static function: whether after
    each of two reloads they run the new code, and the new code removes them. Its lines, or None"""
    print("\n== a bound method passed as a value, across a reload (JS)")
    work = os.path.join(HERE, "out", "bind")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "bind"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-bind-server.log"))
    p = None
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-bind.log"), env=env)
        if not p.wait(r"^click v1", timeout=30):
            return None
        # two reloads: the second's listener was added by the first reload's code
        for v in ["v2", "v3"]:
            was = {"v2": "v1", "v3": "v2"}[v]
            button = os.path.join(work, "src", "Button.hx")
            text = open(button).read()
            save(button, text.replace(f'"click {was}"', f'"click {v}"').replace(f'"tick {was}"', f'"tick {v}"'))
            if not p.wait(r"^removed=", timeout=60):
                return None
        # (lines can come together in one read: taken from the log)
        return [l for l in open(p.log).read().splitlines() if l.startswith(("click v", "tick v", "removed="))]
    finally:
        if p:
            p.stop()
        server.stop()


def dev_dynamic():
    """a copy of dynamic/ served and run in node, with haxe.Log.trace and Fmt.label replaced by
    the main class and Fmt.tag left alone: whether after each of two reloads the replaced ones
    are still the program's (Fmt.label's replacement the new code's) and Fmt.tag the new
    code's. Its lines, or None"""
    print("\n== a dynamic function the program replaced, across a reload (JS)")
    work = os.path.join(HERE, "out", "dynamic")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "dynamic"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-dynamic-server.log"))
    p = None
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-dynamic.log"), env=env)
        if not p.wait(r"tag v1", timeout=30):
            return None
        fmt = os.path.join(work, "src", "Fmt.hx")
        for was, v in [("v1", "v2"), ("v2", "v3")]:
            save(fmt, open(fmt).read().replace(was, v))
            if not p.wait(rf"tag {v}", timeout=60):
                return None
        # (lines can come together in one read: taken from the log)
        return [l for l in open(p.log).read().splitlines() if "fancy v" in l or "plain v" in l or l.startswith("tag v")]
    finally:
        if p:
            p.stop()
        server.stop()


def dev_tls():
    """relist/ served with tools/tls-proxy.js as a sidecar, with a certificate made for the
    test: whether the bundle comes the same over HTTPS as over HTTP, the server's
    local-only endpoints are refused through the proxy, and the proxy stops with the server.
    True, False, or "skipped" when there is no openssl to make the certificate"""
    print("\n== the TLS proxy tool, as a sidecar")
    import ssl, urllib.error, urllib.request
    openssl = shutil.which("openssl")
    if openssl is None:
        print("    skipped: no openssl to make a certificate")
        return "skipped"
    work = os.path.join(HERE, "out", "tls")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "relist"), work)
    cert, key = os.path.join(work, "cert.pem"), os.path.join(work, "key.pem")
    made = subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
                           "-keyout", key, "-out", cert], capture_output=True, text=True)
    if made.returncode != 0:
        print("    !! openssl: " + made.stderr.strip())
        return False
    ports = []
    for _ in range(2):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            ports.append(s.getsockname()[1])
    port, tls_port = ports
    sidecar = json.dumps(["node", "{hotreload}/tools/tls-proxy.js", "--port", str(tls_port), "--to", "{port}", "--cert", cert, "--key", key])
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "--sidecar", sidecar,
                            "build.hxml"], os.path.join(LOGS, "dev-tls.log"))
    unverified = ssl.create_default_context()
    unverified.check_hostname = False
    unverified.verify_mode = ssl.CERT_NONE

    def get(url, context=None):
        try:
            with urllib.request.urlopen(url, context=context, timeout=10) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    try:
        if not server.wait(r"hotreload: tls: https://", timeout=120):
            return False
        plain = get(f"http://127.0.0.1:{port}/main.js")
        secure = get(f"https://127.0.0.1:{tls_port}/main.js", unverified)
        if plain[0] != 200 or secure != plain:
            print(f"    !! main.js over HTTPS: {secure[0]}, {len(secure[1])} bytes; over HTTP: {plain[0]}, {len(plain[1])} bytes")
            return False
        # (%5F is "_": the dev server decodes a path, so the proxy must too)
        for path in ["/__hotreload_stop", "/%5F_hotreload_stop", "/__hotreload_project?x=1"]:
            status = get(f"https://127.0.0.1:{tls_port}{path}", unverified)[0]
            if status != 403:
                print(f"    !! {path} through the proxy: {status}, expected 403")
                return False
        # The dev server refuses one a proxy passed on, whichever proxy it is.
        marked = urllib.request.Request(f"http://127.0.0.1:{port}/__hotreload_stop", headers={"X-Forwarded-For": "192.168.1.50"})
        status = get(marked)[0]
        if status != 403:
            print(f"    !! /__hotreload_stop with X-Forwarded-For, to the dev server: {status}, expected 403")
            return False
        if get(f"http://127.0.0.1:{port}/__hotreload_project")[0] != 200:
            print("    !! /__hotreload_project from this machine is refused")
            return False
    finally:
        server.stop()
    # The proxy's input closed with the server: it stops, and its port is free again.
    deadline = time.time() + 10
    while time.time() < deadline:
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", tls_port)) != 0:
                return True
        time.sleep(0.2)
    print("    !! the proxy still serves after the server stopped")
    return False


def dev_isolated():
    """isolated/, served with and without --cross-origin-isolated: whether the isolation
    headers come only with it, and the page is isolated with them (SharedArrayBuffer there),
    in headless Chromium when there is one. True, False, or None when the server didn't start"""
    print("\n== cross-origin isolation, when asked for")
    import urllib.request
    work = os.path.join(HERE, "out", "isolated")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "isolated"), work)
    for flag in [[], ["--cross-origin-isolated"]]:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        name = "on" if flag else "off"
        server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port)] + flag + ["build.hxml"],
                         os.path.join(LOGS, f"dev-isolated-{name}-server.log"))
        browser = None
        try:
            if not server.wait(r"hotreload: ready", timeout=120, show=False):
                return None
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/index.html", timeout=10) as r:
                headers = (r.headers.get("Cross-Origin-Opener-Policy"), r.headers.get("Cross-Origin-Embedder-Policy"))
            want = ("same-origin", "require-corp") if flag else (None, None)
            print(f"    | {name}: {headers}")
            if headers != want:
                print(f"    !! headers {headers}, expected {want}")
                return False
            chromium = headless_chromium()
            if flag and chromium:
                browser = Program(work, [chromium, "--no-sandbox", "--enable-logging=stderr", "--v=0",
                                         "--user-data-dir=" + os.path.join(work, "profile"), f"http://127.0.0.1:{port}/index.html"],
                                  os.path.join(LOGS, "dev-isolated-browser.log"))
                deadline = time.time() + 60
                said = None
                while said is None and time.time() < deadline:
                    found = re.findall(r'"(isolated-test [^"]*)"', open(browser.log).read())
                    said = found[0] if found else None
                    time.sleep(0.1)
                print(f"    | {said}")
                if said != "isolated-test isolated=true shared=true":
                    return False
        finally:
            if browser:
                browser.stop()
            server.stop()
    return True


def dev_loop():
    """loop/, edited twice: inside main's `while` loop, then inside its `for` loop. Its
    reload messages about main, or None"""
    print("\n== an edit inside a loop in main, said (JS)")
    work = os.path.join(HERE, "out", "loop")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "loop"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-loop-server.log"))
    p = None
    main = os.path.join(work, "src", "Main.hx")
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-loop.log"), env=env)
        if not p.wait(r"^frame v1", timeout=30):
            return None
        for old, new in [('"frame v1"', '"frame v2"'), ('"setup v1"', '"setup v2"')]:
            save(main, open(main).read().replace(old, new))
            if not p.wait(r"^hotreload: reload: done", timeout=60):
                return None
            time.sleep(0.3)
        return [l for l in open(p.log).read().splitlines() if l.startswith("hotreload: main:")]
    finally:
        if p:
            p.stop()
        server.stop()


def served_edit(name, edit_to, wait_first, prefixes):
    """a copy of name/ served with hotreload.DevServer and run in node, until it says
    wait_first, then edit_to(src) edits its sources, once: its lines with the prefixes, from
    the start to the reload's end, or None"""
    work = os.path.join(HERE, "out", name)
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, name), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, f"dev-{name}-server.log"))
    p = None
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, f"dev-{name}.log"), env=env)
        if not p.wait(wait_first, timeout=30):
            return None
        edit_to(os.path.join(work, "src"))
        # (what the main class's afterReload says comes before reload: done)
        if not p.wait(r"^hotreload: reload: done", timeout=60):
            return None
        return [l for l in open(p.log).read().splitlines() if l.startswith(prefixes)]
    finally:
        if p:
            p.stop()
        server.stop()


def dev_enums():
    """enums/, edited once: a constructor put before the others, and a static's first value
    edited to an enum constant. Whether enum values a closure holds (which the reload
    doesn't walk to) still match their cases and compare equal to the new code's
    constants, as do the walked and the new ones. Its lines, or None"""
    print("\n== enum values across a reload that reorders their constructors (JS)")

    def edit_to(src):
        game = os.path.join(src, "Game.hx")
        text = open(game).read()
        save(game, text.replace("enum Mood {\n\tHappy;", "enum Mood {\n\tCalm;\n\tHappy;").replace("edited:Mood = Happy", "edited:Mood = Sad"))

    return served_edit("enums", edit_to, r"^enums ", ("enums ", "hotreload: enum:"))


def dev_collections():
    """collections/, edited once: an enum's constructors reordered (D first), and a class
    that gains a field with an initializer. Whether an enum-keyed map still finds every key,
    and a native Map's key and a native Set's item get the new field. Its lines, or None"""
    print("\n== collections across a reload (JS)")

    def edit_to(src):
        main = os.path.join(src, "Main.hx")
        text = open(main).read()
        for old, new in [("\tA;\n\tB;\n\tC;\n\tD;", "\tD;\n\tA;\n\tB;\n\tC;"),
                         ('public var name = "k";', 'public var name = "k";\n\tpublic var extra = 5;')]:
            assert old in text, old
            text = text.replace(old, new)
        save(main, text)

    return served_edit("collections", edit_to, r"^collections ", ("collections ",))


def headless_chromium():
    """a headless Chromium to open a page with: $CHROMIUM, or Playwright's (where
    $PLAYWRIGHT_BROWSERS_PATH puts it, or its cache on Linux, macOS or Windows), or None"""
    import glob
    if os.environ.get("CHROMIUM"):
        return os.environ["CHROMIUM"]
    caches = [os.environ.get("PLAYWRIGHT_BROWSERS_PATH"), os.path.expanduser("~/.cache/ms-playwright"),
              os.path.expanduser("~/Library/Caches/ms-playwright"), os.path.join(os.environ.get("LOCALAPPDATA", ""), "ms-playwright")]
    for cache in caches:
        if not cache or not os.path.isdir(cache):
            continue
        found = sorted(glob.glob(os.path.join(cache, "chromium_headless_shell-*", "*", "chrome-headless-shell*")))
        found = [f for f in found if os.path.isfile(f) and os.path.basename(f) in ("chrome-headless-shell", "chrome-headless-shell.exe")]
        if found:
            return found[-1]
    return None


def dev_worker():
    """worker/, served and opened in headless Chromium: a page that starts a web worker from
    the hot bundle. Whether both report the new code after an edit. Their lines, "skipped"
    when there is no headless Chromium, or None"""
    print("\n== a web worker started from the hot bundle (JS, headless Chromium)")
    chromium = headless_chromium()
    if chromium is None:
        print("    skipped: no headless Chromium (set CHROMIUM, or install Playwright's)")
        return "skipped"
    work = os.path.join(HERE, "out", "worker")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "worker"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-worker-server.log"))
    browser = None
    console = r'CONSOLE.*?\] "(worker-test [^"]*)"'
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        # (its console lines are in its log, with --enable-logging)
        browser = Program(work, [chromium, "--no-sandbox", "--enable-logging=stderr", "--v=0",
                                 "--user-data-dir=" + os.path.join(work, "profile"), f"http://127.0.0.1:{port}/index.html"],
                          os.path.join(LOGS, "dev-worker-browser.log"))

        def seen():
            return re.findall(console, open(browser.log).read())

        def wait_for(lines):
            deadline = time.time() + 60
            while time.time() < deadline:
                if all(l in seen() for l in lines):
                    return True
                time.sleep(0.1)
            print(f"    !! timed out waiting for {lines}")
            return False

        if not wait_for(["worker-test page v1", "worker-test worker v1"]):
            return None
        main = os.path.join(work, "src", "Main.hx")
        save(main, open(main).read().replace(" v1');", " v2');"))
        if not wait_for(["worker-test page v2", "worker-test worker v2"]):
            return None
        lines = seen()
        for l in lines:
            print("    | " + l)
        return sorted(lines)
    finally:
        if browser:
            browser.stop()
        server.stop()


def dev_frames():
    """frames/, served and opened in headless Chromium: whether a loop that an error in a frame
    ended goes on after the reload that fixes it, once, and nothing else is started. Its lines,
    "skipped" when there is no headless Chromium, or None"""
    print("\n== an error in a frame, and its fix (JS, headless Chromium)")
    chromium = headless_chromium()
    if chromium is None:
        print("    skipped: no headless Chromium (set CHROMIUM, or install Playwright's)")
        return "skipped"
    work = os.path.join(HERE, "out", "frames")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "frames"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-frames-server.log"))
    browser = None
    console = r'CONSOLE.*?\] "(frames-test [^"]*)"'
    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        # (its console lines are in its log, with --enable-logging)
        browser = Program(work, [chromium, "--no-sandbox", "--enable-logging=stderr", "--v=0",
                                 "--user-data-dir=" + os.path.join(work, "profile"), f"http://127.0.0.1:{port}/index.html"],
                          os.path.join(LOGS, "dev-frames-browser.log"))

        def seen():
            return re.findall(console, open(browser.log).read())

        def wait_for(lines):
            deadline = time.time() + 60
            while time.time() < deadline:
                if all(l in seen() for l in lines):
                    return True
                time.sleep(0.1)
            print(f"    !! timed out waiting for {lines}")
            return False

        if not wait_for(["frames-test v1", DEV_FRAMES[0]]):
            return None
        main = os.path.join(work, "src", "Main.hx")
        edit(main, "BROKEN = false", "BROKEN = true")
        for l in ["frames: stopped by an error in a frame", "reload: done"]:
            deadline = time.time() + 60
            while l not in open(browser.log).read():
                if time.time() > deadline:
                    print("    !! timed out waiting for " + l)
                    return None
                time.sleep(0.1)
        time.sleep(0.5)
        save(main, open(main).read().replace("BROKEN = true", "BROKEN = false").replace('VERSION = "v1"', 'VERSION = "v2"'))
        if not wait_for([DEV_FRAMES[1]]):
            return None
        lines = seen()
        for l in lines:
            print("    | " + l)
        return [l for l in lines if " last=" in l]
    finally:
        if browser:
            browser.stop()
        server.stop()


# What dev_status reads after each save, with `?wait`: the state, the version that runs, and a part
# of its first error or note.
DEV_STATUS = [
    ("no page", None, ""),
    ("running", 0, ""),
    ("stopped", 1, "Error: broken"),
    ("failed", 1, "Main.hx:"),
    ("running", 2, ""),
    ("refused", 2, "no start"),
    ("running", 4, ""),
    ("no page", None, ""),
]


def dev_status():
    """frames/, served and opened in headless Chromium: what /__hotreload_status?wait answers when
    it is asked right after each save. Its states as in DEV_STATUS, "skipped" when there is no
    headless Chromium, or None"""
    print("\n== the status after a save (JS, headless Chromium)")
    chromium = headless_chromium()
    if chromium is None:
        print("    skipped: no headless Chromium (set CHROMIUM, or install Playwright's)")
        return "skipped"
    work = os.path.join(HERE, "out", "status")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "frames"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-status-server.log"))
    browser = None
    seen = []

    def ask(wait="?wait"):
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/__hotreload_status{wait}", timeout=130) as r:
            return json.load(r)

    def note():
        status = ask()
        print(f"    | {status['state']}: {status['message']} {status['errors'][:1]}")
        want = DEV_STATUS[len(seen)][2] if len(seen) < len(DEV_STATUS) else ""
        said = "\n".join(status["errors"])
        seen.append((status["state"], status["running"], want if want and want in said else said))

    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        note()
        browser = Program(work, [chromium, "--no-sandbox", "--enable-logging=stderr", "--v=0",
                                 "--user-data-dir=" + os.path.join(work, "profile"), f"http://127.0.0.1:{port}/index.html"],
                          os.path.join(LOGS, "dev-status-browser.log"))
        deadline = time.time() + 60
        while ask("")["pages"] == 0 and time.time() < deadline:
            time.sleep(0.1)
        note()
        main = os.path.join(work, "src", "Main.hx")
        good = open(main).read()
        for text in [good.replace("BROKEN = false", "BROKEN = true"),
                     good + "\nclass Wrong { static var x:Int = missing; }\n",
                     good + "\n",
                     good.replace("class Main {", "class Main {\n\tstatic var start = begin();\n\tstatic function begin():Int throw new js.lib.Error(\"no start\");\n", 1),
                     good + "\n\n"]:
            save(main, text)
            note()
        browser.stop()
        browser = None
        deadline = time.time() + 20
        while ask("")["pages"] > 0 and time.time() < deadline:
            time.sleep(0.1)
        note()
        return seen
    finally:
        if browser:
            browser.stop()
        server.stop()


def dev_first():
    """first/, served, and one file saved: whether the first save compiles that file only, and not
    the whole program again. How often the class that wasn't saved was compiled, or None"""
    print("\n== the first save")
    work = os.path.join(HERE, "out", "first")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "first"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    log = os.path.join(LOGS, "dev-first-server.log")
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"], log)
    try:
        if not server.wait(r"hotreload: ready", timeout=120):
            return None
        edit(os.path.join(work, "src", "Game.hx"), '"first"', '"second"')
        if not server.wait(r"hotreload: build: done", timeout=120):
            return None
        if '"second"' not in open(os.path.join(work, "out", "main.js")).read():
            return None
        return open(log).read().count("first-save: Other compiled")
    finally:
        server.stop()


def dev_code():
    """code/, edited once in what a reload cannot bring in: main, a closure main made, the
    constructor of an object made before, a field initializer, a field's type, and a field
    renamed. Its
    lines: the reload's messages, sorted, and what the program says, or None"""
    print("\n== what a reload cannot bring in, said (JS)")

    def edit_to(src):
        main = os.path.join(src, "Main.hx")
        text = open(main).read()
        for old, new in [("\t\tenemy = new Enemy();\n", "\t\tenemy = new Enemy();\n\t\tsay(\"main v2\");\n"),
                         ('"tick v1"', '"tick v2"'), ("hp = 3;", "hp = 4;"), ("var hp:Int;", "var hp:Float;"), ("shield = 10;", "shield = 20;"),
                         ("var mana = 5;", "var energy = 5;"), ("var mood = Calm;", "var mood = Angry;"),
                         ("var stance:Stance = Guard;", "var stance:Stance = Charge;"), ("enum Mood {\n\tCalm;", "enum Mood {\n\tBored;\n\tCalm;"), ('return "version v1";', 'return "version v2";'),
                         ('static function extra()\n\t\treturn "";', "static function extra()\n\t\treturn ' unlisten=${unlisten()} detached=${detached()}';")]:
            assert old in text, old
            text = text.replace(old, new)
        save(main, text)

    lines = served_edit("code", edit_to, r"^code ", ("code ", "hotreload: main:", "hotreload: constructor:", "hotreload: field:", "hotreload: closure:"))
    if lines is None:
        return None
    return sorted(l for l in lines if l.startswith("hotreload:")) + [l for l in lines if not l.startswith("hotreload:")]


def dev_constants():
    """constants/, edited four times: two constants in a file of their own, a function a static
    holds removed, a loop that never ends, and its fix. Its lines, each uncaught error once, or
    None"""
    print("\n== constants edited, a held function removed, an endless loop (JS)")
    work = os.path.join(HERE, "out", "constants")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "constants"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-constants-server.log"))
    p = None
    main, config = (os.path.join(work, "src", f) for f in ("Main.hx", "Config.hx"))

    def change(path, *pairs):
        text = open(path).read()
        for old, new in pairs:
            assert old in text, old
            text = text.replace(old, new)
        save(path, text)

    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-constants.log"), env=env)
        if not p.wait(r"^constants ", timeout=30):
            return None
        for path, pairs, until in [
                (config, [("BASE = 3", "BASE = 5"), ("MAX_HP = 10", "MAX_HP = 20")], r"^hotreload: reload: done"),
                (main, [('\tstatic function oldOne()\n\t\treturn "old";\n', ""), ("\t\theld = oldOne;\n", "")], r"^hotreload: reload: done"),
                (main, [("\t\tticks++;", "\t\twhile (ticks > 0) {}")], r"^constants uncaught"),
                (main, [("\t\twhile (ticks > 0) {}", "\t\tticks++;")], r"^hotreload: reload: done")]:
            change(path, *pairs)
            if not p.wait(until, timeout=60):
                return None
            time.sleep(0.3)
        lines = [l for l in open(p.log).read().splitlines()
                 if l.startswith(("constants ", "hotreload: static:", "hotreload: field:", "hotreload: function:", "hotreload: loop:"))]
        return [l for i, l in enumerate(lines) if not l.startswith("constants uncaught") or l not in lines[:i]]
    finally:
        if p:
            p.stop()
        server.stop()


def dev_imports():
    """imports/, edited twice: fields added to the carried-over box, in the same reload as a
    class that fails as the bundle loads, then that class fixed alone. The second reload's
    box module is the one the compilation server kept from the first. Its lines, or None"""
    print("\n== classes that import each other's statics, and fields added across a failed load (JS)")
    work = os.path.join(HERE, "out", "imports")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "imports"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-imports-server.log"))
    p = None

    def change(name, *pairs):
        path = os.path.join(work, "src", "game", name)
        text = open(path).read()
        for old, new in pairs:
            assert old in text, old
            text = text.replace(old, new)
        save(path, text)

    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-imports.log"), env=env)
        if not p.wait(r"^imports v1", timeout=30):
            return None
        # (one save of both files, so one build has both)
        late = os.path.join(work, "src", "game", "Late.hx")
        box = os.path.join(work, "src", "game", "Box.hx")
        box_text = open(box).read()
        for old, new in [("\tvar names = [keyOf(\"a\")];\n", "\tvar names = [keyOf(\"a\")];\n\tpublic final mode:Fit = Cover;\n\tvar tags = [keyOf(\"t\")];\n"),
                         ("'imports v1 fit=$fit names=$names'", "'imports v2 fit=$fit names=$names mode=$mode tags=$tags'")]:
            assert old in box_text, old
            box_text = box_text.replace(old, new)
        late_text = open(late).read().replace("ready = true;", "ready = Main.fail() == 0;")
        save(late, late_text)
        save(box, box_text)
        if not p.wait(r"^hotreload: reload: (done|cannot load)", timeout=60):
            return None
        time.sleep(0.5)
        change("Late.hx", ("ready = Main.fail() == 0;", "ready = true;"))
        if not p.wait(r"^imports v2", timeout=60):
            return None
        return [re.sub(r"cannot load .*", "cannot load", l) for l in open(p.log).read().splitlines()
                if l.startswith(("imports ", "hotreload: reload: failed", "hotreload: reload: cannot"))]
    finally:
        if p:
            p.stop()
        server.stop()


def dev_recovery():
    """recovery/, edited five times. An abstract's statics are kept, and an edited first value
    resets one. A hook that throws is reported and the reload completes. Reloads go on after
    it. A bundle whose static initializer throws fails to load, and the running code's enum
    constants keep their indices (a check every 100 ms reports a wrong one). The fix loads.
    Its lines, or None"""
    print("\n== reloads after a failure, and an abstract's statics (JS)")
    work = os.path.join(HERE, "out", "recovery")
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "recovery"), work)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = Program(work, ["haxe", "-lib", "hotreload-hx", "--run", "hotreload.DevServer", "--port", str(port), "build.hxml"],
                     os.path.join(LOGS, "dev-recovery-server.log"))
    p = None
    main = os.path.join(work, "src", "Main.hx")

    def change(*pairs):
        text = open(main).read()
        for old, new in pairs:
            assert old in text, old
            text = text.replace(old, new)
        save(main, text)

    try:
        if not server.wait(r"hotreload: ready", timeout=120, show=False):
            return None
        env = dict(os.environ, HOTRELOAD_URL=f"http://127.0.0.1:{port}/__hotreload")
        p = Program(work, ["node", "out/main.js"], os.path.join(LOGS, "dev-recovery.log"), env=env)
        if not p.wait(r"^recovery v1", timeout=30):
            return None
        steps = [
            [("recovery v1", "recovery v2"), ("edited = 10;", "edited = 11;")],
            [("recovery v2", "recovery v3"), ("class Game {\n", "class Game {\n\t@:afterHotReload static function boom()\n\t\tthrow \"boom\";\n\n")],
            [("recovery v3", "recovery v4")],
            [("recovery v4", "recovery v5"), ("enum Mood {\n", "enum Mood {\n\tCalm;\n"), ("public static var held:Mood;", "public static var held:Mood;\n\tstatic var bad = Main.fail();")],
            [("\n\tstatic var bad = Main.fail();", "")],
        ]
        for step in steps:
            change(*step)
            if not p.wait(r"^hotreload: reload: (done|cannot load)", timeout=60):
                return None
            time.sleep(0.5)
        return [re.sub(r"cannot load .*", "cannot load", l) for l in open(p.log).read().splitlines()
                if l.startswith(("recovery ", "hotreload: hook:", "hotreload: static:", "hotreload: reload: failed", "hotreload: reload: cannot"))]
    finally:
        if p:
            p.stop()
        server.stop()


def server():
    """the program built through a compilation server, as the DevServer and an editor do:
    four builds, the later ones from the server's cache, into an output directory that
    isn't there yet. Each build's hotreload warnings: a build whose main class came from
    the cache says nothing about its calls"""
    print("\n== compilation server")
    fresh_sources()
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    out = os.path.join(HERE, "out", "server")
    shutil.rmtree(out, ignore_errors=True)
    srv = subprocess.Popen(["haxe", "--wait", str(port)], cwd=HERE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        import time
        time.sleep(1)
        output = ["--js", "out/server/main.js"]
        results = []
        for reload in [False, False, True, True]:
            extra = ["-D", "hotreload_reload"] if reload else []
            r = subprocess.run(["haxe", "--connect", str(port), "-cp", "src", "-lib", "hotreload-hx", "--main", "Main", "-D", "hotreload"]
                               + extra + output, cwd=HERE, capture_output=True, text=True)
            lines = sorted(l.strip() for l in r.stderr.splitlines() if "hotreload:" in l)
            print(f"    | build {len(results) + 1}: exit {r.returncode}, {len(lines)} hotreload warnings")
            for l in lines:
                print("    |   " + l)
            results.append({"code": r.returncode, "warnings": lines})
        return results
    finally:
        srv.kill()
        srv.wait()


WARNINGS = sorted([
    "warn/Warn.hx:6: characters 2-7 : Warning : hotreload: @:hot is deprecated: every static is kept now. Remove it, or use @:resetOnHotReload to reset a static on every reload.",
])


# the listener's lines: before the reloads, then after each one, the new code's, and removed by it
DEV_BIND = ["click v1", "tick v1", "click v2", "tick v2", "removed=true listeners=0",
            "click v3", "tick v3", "removed=true listeners=0"]

# the dynamic-function test's lines: before the reloads, then after each one. The trace stays
# the program's, Fmt.label stays fancy (the new code's fancy), and Fmt.tag is the new code's
DEV_DYNAMIC = ["trace fancy v1 x", "tag v1", "trace fancy v2 x", "tag v2", "trace fancy v3 x", "tag v3"]

# the enum test's lines: before the reload, the moved constructor with arguments, and after.
# The captured Angry(3) matches Sad's case: a value with arguments the reload doesn't reach
# can't be kept, only said
DEV_ENUMS = ["enums held=sad captured=sad angry3 true edited=happy false",
             "hotreload: enum: Mood.Angry moved (index 2 to 3, unreached values match another case)",
             "enums held=sad captured=sad sad true edited=sad true"]

# the code-change test's lines: the reload's messages, sorted, then the program's, before and
# after. The program's are the same: none of the edits reaches what was already made
DEV_CODE = ["hotreload: closure: src/Main.hx:31 changed (in Main.main, ones made before the reload run the old body)",
            "hotreload: constructor: Enemy changed (existing objects not constructed again)",
            "hotreload: field: Enemy.hp type changed (Int to Float, existing objects keep their values)",
            "hotreload: field: Enemy.mana renamed to Enemy.energy (values moved)",
            "hotreload: field: Enemy.mood initializer changed (Calm to Angry, existing objects at Calm take Angry)",
            "hotreload: field: Enemy.shield initializer changed (10 to 20, existing objects at 10 take 20)",
            "hotreload: field: Enemy.stance initializer changed (Guard to Charge, existing objects at Guard take Charge)",
            "hotreload: main: Main.main changed (not run again); use an @:afterHotReload hook",
            # the one at its first values takes the new ones, the tuned one keeps its own; the
            # one only a closure holds switches over at its first method call
            "code tick v1 enemy=[hp=3 shield=10 mana=5 energy=null mood=Calm stance=1] tuned=[hp=3 shield=15 mana=5 energy=null mood=Sleepy stance=3] hidden=[hp=3 shield=10 mana=5 energy=null mood=Calm stance=1]",
            # the listener added before is removed, and an old method called with no object runs the new code
            "code unlisten=0 detached=version v2 tick v1 enemy=[hp=3 shield=20 mana=null energy=5 mood=Angry stance=2] tuned=[hp=3 shield=15 mana=null energy=5 mood=Sleepy stance=3] hidden=[hp=3 shield=20 mana=null energy=5 mood=Angry stance=2]"]

# the loop test's lines: an edit inside main's while loop names the loop, one inside its
# for loop (setup that has run) doesn't
# the constants test's lines: seed kept, as it is another number each time it is worked out
DEV_CONSTANTS = ["constants speed=6 seed=kept hurt=7 whole=10 held=old",
                 "hotreload: field: Enemy.hp initializer changed (10 to 20, existing objects at 10 take 20)",
                 "hotreload: static: Config.MAX_HP reset (initial value changed: 10 to 20)",
                 "hotreload: static: Main.speed reset (initial value changed: Config.BASE * 2 is now 10, was 6)",
                 "constants speed=10 seed=kept hurt=7 whole=20 held=old",
                 "hotreload: function: Main.oldOne is gone from the new code (anything that still holds it runs its old body)",
                 "constants speed=10 seed=kept hurt=7 whole=20 held=old",
                 "constants speed=10 seed=kept hurt=7 whole=20 held=old",
                 "hotreload: loop: stopped after 1 s in a loop that did not end (the error has its line); edit it and save",
                 "constants uncaught hotreload: an endless loop, stopped",
                 "constants speed=10 seed=kept hurt=7 whole=20 held=old"]

DEV_LOOP = ["hotreload: main: Main.main changed in the loop at src/Main.hx:13 (a running loop keeps its old body); move the body into a function the loop calls",
            "hotreload: main: Main.main changed (not run again); use an @:afterHotReload hook"]

# the recovery test's lines: no "recovery wrong" among them (the running code's enum
# constants keep their indices after a failed load)
DEV_RECOVERY = ["recovery v1 count=2 edited=20",
                "hotreload: static: Counter.edited reset (initial value changed: 10 to 11)",
                "recovery v2 count=2 edited=11",
                "hotreload: hook: Game.boom failed (boom)", "recovery v3 count=2 edited=11",
                "hotreload: hook: Game.boom failed (boom)", "recovery v4 count=2 edited=11",
                "hotreload: reload: cannot load",
                "hotreload: hook: Game.boom failed (boom)", "recovery v5 count=2 edited=11"]

# the imports test's lines: the box before, the failed load, and the box after the fix,
# its added fields from their first values
DEV_IMPORTS = ["imports v1 fit=1 names=[box:a]",
               "hotreload: reload: cannot load",
               "imports v2 fit=1 names=[box:a] mode=2 tags=[box:t]"]

# the collections test's lines, before and after: every key found, the new field on both
DEV_COLLECTIONS = ["collections moods=a,b,c,d key=k,null item=k,null",
                   "collections moods=a,b,c,d key=k,5 item=k,5"]

# the worker test's lines, sorted: the page and the worker, each before and after the reload
DEV_FRAMES = ["frames-test v1 last=30 first=as many cancelled=runs once=0",
              "frames-test v2 last=30 first=as many cancelled=stopped once=1"]
DEV_WORKER = ["worker-test page v1", "worker-test page v2", "worker-test worker v1", "worker-test worker v2"]


def check(name, result):
    """what the test found, against what's expected"""
    failures = 0
    for key in EXPECTED:
        if result[key] != EXPECTED[key]:
            print(f"  FAILED {name}, {key}: {result[key]!r}, expected {EXPECTED[key]!r}")
            failures += 1
    for i, b in enumerate(result.get("server", [])):
        if b["code"] != 0 or b["warnings"] != []:
            print(f"  FAILED {name}, compilation server build {i + 1}: exit {b['code']}, warnings {b['warnings']!r}")
            failures += 1
    if result["order"]:
        print(f"  FAILED {name}, the order/ build: {result['order']!r}")
        failures += 1
    if result["own"]:
        print(f"  FAILED {name}, hotreload-hx's src/ as a project class path: {result['own']!r}")
        failures += 1
    if result["macro_loads"]:
        print(f"  FAILED {name}, a hot build's macros loaded eval's threads or libuv (haxe.Timer?): {result['macro_loads']!r}")
        failures += 1
    if result.get("local_repo"):
        print(f"  FAILED {name}, a library in the project's own repository: {result['local_repo']!r}")
        failures += 1
    if result.get("dev_relist") is False:
        print(f"  FAILED {name}: the DevServer didn't build with a class path added to its hxml as it ran")
        failures += 1
    if "dev_bind" in result and result["dev_bind"] != DEV_BIND:
        print(f"  FAILED {name}, a bound method across reloads: {result['dev_bind']!r}, expected {DEV_BIND!r}")
        failures += 1
    if "dev_dynamic" in result and result["dev_dynamic"] != DEV_DYNAMIC:
        print(f"  FAILED {name}, a replaced dynamic function across reloads: {result['dev_dynamic']!r}, expected {DEV_DYNAMIC!r}")
        failures += 1
    if "dev_enums" in result and result["dev_enums"] != DEV_ENUMS:
        print(f"  FAILED {name}, enum values across a reload: {result['dev_enums']!r}, expected {DEV_ENUMS!r}")
        failures += 1
    if "dev_code" in result and result["dev_code"] != DEV_CODE:
        print(f"  FAILED {name}, what a reload cannot bring in: {result['dev_code']!r}, expected {DEV_CODE!r}")
        failures += 1
    if "dev_constants" in result and result["dev_constants"] != DEV_CONSTANTS:
        print(f"  FAILED {name}, constants, a removed function, an endless loop: {result['dev_constants']!r}, expected {DEV_CONSTANTS!r}")
        failures += 1
    if "dev_loop" in result and result["dev_loop"] != DEV_LOOP:
        print(f"  FAILED {name}, an edit inside a loop in main: {result['dev_loop']!r}, expected {DEV_LOOP!r}")
        failures += 1
    if "dev_imports" in result and result["dev_imports"] != DEV_IMPORTS:
        print(f"  FAILED {name}, classes that import each other's statics: {result['dev_imports']!r}, expected {DEV_IMPORTS!r}")
        failures += 1
    if "dev_recovery" in result and result["dev_recovery"] != DEV_RECOVERY:
        print(f"  FAILED {name}, reloads after a failure: {result['dev_recovery']!r}, expected {DEV_RECOVERY!r}")
        failures += 1
    if "dev_collections" in result and result["dev_collections"] != DEV_COLLECTIONS:
        print(f"  FAILED {name}, collections across a reload: {result['dev_collections']!r}, expected {DEV_COLLECTIONS!r}")
        failures += 1
    if "dev_worker" in result and result["dev_worker"] not in ("skipped", DEV_WORKER):
        print(f"  FAILED {name}, a web worker across a reload: {result['dev_worker']!r}, expected {DEV_WORKER!r}")
        failures += 1
    if "dev_frames" in result and result["dev_frames"] not in ("skipped", DEV_FRAMES):
        print(f"  FAILED {name}, an error in a frame and its fix: {result['dev_frames']!r}, expected {DEV_FRAMES!r}")
        failures += 1
    if result.get("dev_status") not in ("skipped", DEV_STATUS):
        print(f"  FAILED {name}, the status after a save: {result.get('dev_status')!r}, expected {DEV_STATUS!r}")
        failures += 1
    if result.get("dev_first") != 1:
        print(f"  FAILED {name}: the first save compiled a class that wasn't saved (compiled {result.get('dev_first')!r} times, expected 1)")
        failures += 1
    if result.get("dev_watch") is False:
        print(f"  FAILED {name}: the DevServer didn't watch and build a directory it was told to watch")
        failures += 1
    if result.get("dev_isolated") is not True:
        print(f"  FAILED {name}: --cross-origin-isolated didn't send its headers only when asked, or didn't isolate the page")
        failures += 1
    if result.get("dev_tls") is False:
        print(f"  FAILED {name}: the TLS proxy tool didn't serve the build, refuse the local-only endpoints, or stop with the server")
        failures += 1
    if result.get("dev_output") is False:
        print(f"  FAILED {name}: the DevServer's build warnings didn't come before it served")
        failures += 1
    if result["warnings"] != WARNINGS:
        print(f"  FAILED {name}, warnings: {result['warnings']!r}, expected {WARNINGS!r}")
        failures += 1
    if failures == 0:
        print(f"  ok: {name}, as expected")
    return failures


if __name__ == "__main__":
    os.makedirs(LOGS, exist_ok=True)
    result = program()
    result["warnings"] = warnings()
    result["order"] = order()
    result["own"] = own()
    result["macro_loads"] = macro_loads()
    result["local_repo"] = local_repo()
    result["dev_output"] = dev_output()
    result["dev_relist"] = dev_relist()
    result["dev_watch"] = dev_watch()
    result["dev_bind"] = dev_bind()
    result["dev_dynamic"] = dev_dynamic()
    result["dev_enums"] = dev_enums()
    result["dev_collections"] = dev_collections()
    result["dev_status"] = dev_status()
    result["dev_first"] = dev_first()
    result["dev_code"] = dev_code()
    result["dev_worker"] = dev_worker()
    result["dev_frames"] = dev_frames()
    result["dev_tls"] = dev_tls()
    result["dev_isolated"] = dev_isolated()
    result["dev_loop"] = dev_loop()
    result["dev_constants"] = dev_constants()
    result["dev_imports"] = dev_imports()
    result["dev_recovery"] = dev_recovery()
    result["server"] = server()
    print("\n== results")
    failures = check("js", result)
    print("\nall passed" if failures == 0 else f"\n{failures} failed")
    sys.exit(1 if failures else 0)
