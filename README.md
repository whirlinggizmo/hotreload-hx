# hotreload-hx

Hot reload for Haxe programs that run as JavaScript, in a browser or in node.

You save a `.hx` file and the running program switches to the new code within a moment. Nothing
restarts: the score, the level, the loaded textures, the open sockets and the GPU state are all
where you left them. It is built for programs with a loop, like games, editors and visualizers,
where a page reload throws away a lot of state and takes a long time to get back to.

The same code builds as a normal release program, with nothing extra in it.

## Try it

You need Haxe 4.3 or later and a browser. It's tested on Haxe 4.3.7 and on Haxe 5's nightly
build. Install the library from GitHub:

```bash
haxelib git hotreload-hx https://github.com/whirlinggizmo/hotreload-hx
```

Then run the example:

```bash
cd examples/hello
haxe dev.hxml
```

Open http://localhost:8080/. The page prints a greeting about once a second. Open
`src/Hello.hx`, change `name = "world"` to your own name, and save. The page says:

```
Hello, world! (ticks: 12, since the last reload: 12)
hello: reloading...
hotreload: static: Hello.name reset (initial value changed: "world" to "Rob")
hello: reloaded
Hello, Rob! (ticks: 16, since the last reload: 1)
```

A few things happened there:

- The new code is running, so the greeting uses the new name.
- `ticks` kept counting. Static variables keep their values across a reload.
- `name` took the new value because you edited the value it starts with. The reload assumes that
  is what you meant, and says so in the console.
- `sinceReload` is marked `@:resetOnHotReload`, so it started over.

Try changing how often it speaks, or edit `assets/greeting.txt`. The asset change shows up on
the next greeting without a rebuild.

## Using it in your project

Add `-lib hotreload-hx` to your JS build and create a `hotreload.Reloader` in `main`:

```hxml
# build.hxml
-cp src
-lib hotreload-hx
--main Main
--js web/main.js

# as usual, -debug is needed for source maps
-debug

# hot reload needs ES6 or later, so -lib hotreload-hx sets this directly
#-D js-es=6
```

```haxe
class Main {
	static function main() {
		new hotreload.Reloader();
		Game.init();
		js.Browser.window.setInterval(() -> Game.tick(), 16);
	}
}
```

Then run your build through the dev server instead of running `haxe` directly:

```bash
haxe -lib hotreload-hx --run hotreload.DevServer build.hxml
```

```
hotreload: serve: http://localhost:8080/ (web)
hotreload: watch: including src/
hotreload: ready
```

The dev server is a small web server. It builds the program with hot reload turned on, serves
the output directory at http://localhost:8080/, and watches your source directories (`-cp`).
Open that address in a browser to run the page. When you save, it rebuilds in the background and
the page picks up the new code between two frames. If the build fails, the errors appear in the
terminal and the page keeps running the last good build.

To make a release build, run `haxe build.hxml` as usual. Without the dev server, hot reload is
compiled out and `Reloader` does nothing.

To target a later ES version, put `-D js-es=<n>` after `-lib hotreload-hx`.

A hot build writes a few files beside its output: the dev server's build settings and caches
that make the next build faster. Their names start with `.hotreload` or end in
`.hotreload.json`, so two lines in `.gitignore` cover them:

```
web/.hotreload*
web/*.hotreload.json
```

The library's defines and metadata are listed in [Defines and metadata](#defines-and-metadata).

## What survives a reload

### Static variables keep their values

```haxe
static var score = 0;
static var enemies:Array<Enemy> = [];
```

After a reload, `score` and `enemies` are exactly what they were. There are three exceptions:

- **You edited the initial value.** If you change `static var speed = 3.0;` to `4.0`, then
  `speed` becomes `4.0`, whatever the program had set it to. This is the usual way to tune a
  value while the program runs. Editing a constant that
  the initial value is worked out from (`speed = BASE * 2`) does the same. If you change a
  function that it calls, the static keeps its value.
- **It is marked `@:resetOnHotReload`.** It goes back to its initial value on every reload. Use
  this for anything derived from code, such as a cache or a lookup table, so that the new code
  builds it again:

  ```haxe
  @:resetOnHotReload static var layout = computeLayout();
  ```

- **You changed its type to something incompatible.** Changing `Int` to `Float` keeps the
  value. Changing `Int` to `String` resets it.

Each reset prints a line in the console, so nothing changes without you seeing it:

```
hotreload: static: game.Tuning.speed reset (initial value changed: 3.0 to 4.0)
hotreload: static: game.State.mode reset (type changed: Int to String)
hotreload: static: game.State.widened kept (type changed: Int to Float)
```

A static you add starts from its initial value.

A `dynamic` static function that you replace, such as `haxe.Log.trace = myTrace`, keeps your
function across a reload. One you leave alone takes the new code.

### Objects get the new code

Everything reachable from your statics gets the new classes in place. This includes arrays,
maps (keys and values), sets, anonymous structures, class instances and enum values. Existing
references to those objects stay valid, shared objects stay shared, and cycles are fine. An
object that no static leads to, such as one only a lambda holds, switches to the new class the
first time one of its methods is called.

Fields keep their values, with three exceptions that follow what you most likely meant:

```haxe
class Enemy {
	public var hp:Int;       // kept
	public var shield = 10;  // added during a reload: existing enemies get 10
	public var speed = 3.0;  // edited from 2.0: enemies still at 2.0 get 3.0, the rest keep theirs
	public var health = 5;   // renamed from mana: each enemy's mana moves to health
}
```

- **A field you add** starts at its initializer on existing objects.
- **An initializer you edit**, when it's a number, a string, a boolean or an enum's constant
  (`Happy`, or an enum abstract's `Keep`), moves the objects still at the old value to the new
  one. This is how you tune a value or flip a toggle such as `showHitbox` while the program
  runs, as with a static. An object the program changed keeps its own value.
- **A field you rename** keeps its value under the new name. A reload takes it for a rename
  when, in the same save, one field is removed and one is added with the same type and the
  same initializer (or neither has one). Your editor's rename does exactly that.

Each of these prints a line in the console:

```
hotreload: field: game.Enemy.speed initializer changed (2 to 3, existing objects at 2 take 3)
hotreload: field: game.Enemy.mana renamed to game.Enemy.health (values moved)
```

Enum values are rebuilt by constructor name, so adding or reordering constructors does not
break them. Maps keyed by enums are re-sorted to match.

### Callbacks call the new code

A method that you passed somewhere as a value runs the new code after a reload. That covers
both instance methods (`addEventListener("click", onClick)`) and static ones
(`addEventListener("keydown", Game.onKey)`). It is still the same function object, so
`removeEventListener` still removes it.

A closure (a lambda or local function) is different. It keeps the body it was created with,
but anything it calls by name is the new version. So it pays to keep closures thin and put the
work in a named function:

```haxe
Models.load("ship.obj", file -> loaded(file)); // `loaded` is always the newest version
```

### Running code around a reload

Any class can have static functions that run just before a reload (on the old code) and just
after (on the new code). They are useful for rebuilding things the new code needs:

```haxe
@:beforeHotReload static function saveScratch() { ... }
@:afterHotReload static function rebuildCaches() { ... }
```

You can also set callbacks on the `Reloader` you created in `main`:

```haxe
var reloader = new hotreload.Reloader();
reloader.beforeReload = () -> trace("reloading");
reloader.afterReload = () -> trace("reloaded");
```

They run in this order: the old `@:beforeHotReload` functions, `beforeReload`, the swap, the new
`@:afterHotReload` functions, and then `afterReload`.

### Assets

The dev server also watches the files it serves. When you save one, it tells the program
which files changed, and the program decides how to reload them. Nothing is rebuilt.

```haxe
reloader.assetsChanged = urls -> for (url in urls) Game.reloadAsset(url);
```

`urls` are the URLs the files are served at, like `/assets/sounds/fire.ogg`. Deleted files are
included. Hidden files and editor temporary files are not.

Call into your code through a class name, as above, rather than a closure. That way the call
reaches the new code after a reload.

## What a reload can't do

Some edits can't take effect without a restart. A reload notices them and says so in the
console, instead of leaving you to wonder why the change did nothing:

```
hotreload: main: Main.main changed (not run again); use an @:afterHotReload hook
hotreload: constructor: game.Enemy changed (existing objects not constructed again)
hotreload: field: game.Enemy.target initializer changed (existing objects keep their values)
hotreload: field: game.Enemy.hp type changed (Int to Float, existing objects keep their values)
hotreload: field: game.Enemy.hp, game.Enemy.mp removed, game.Enemy.health added (values not moved)
hotreload: closure: src/Game.hx:30 changed (in Game.makeCallback, ones made before the reload run the old body)
hotreload: function: Game.onKey is gone from the new code (anything that still holds it runs its old body)
hotreload: enum: game.Mood.Angry moved (index 2 to 3, unreached values match another case)
```

Each of these comes from one of the limits below. Most have a simple way around them.

### A reload doesn't call anything again

A reload changes what the next call runs, but it doesn't make that call. A function the program
keeps calling, such as one called every frame, runs the new code on its next call. Code that has
already done its job, such as `main`, the constructor of an object that already exists, or the
setup of the current level, only picks up an edit when the program calls it again. For `main`,
that means a restart.

A reload reports edits to `main` and to constructors. It can't tell whether the program will
call any other function again, so it can't report the rest.

To run setup again after a reload, call it from an `@:afterHotReload` function:

```haxe
// Before: editing the walls does nothing until a restart.
static function main() {
	new hotreload.Reloader();
	level.addWalls();
}

// After: the walls are built again on every reload.
@:afterHotReload static function rebuildWalls() {
	level.clearWalls();
	level.addWalls();
}
```

A loop that `main` runs itself is part of `main` too, so an edit to its body doesn't take
effect. A reload names the loop:

```
hotreload: main: Main.main changed in the loop at src/Main.hx:13 (a running loop keeps its old body); move the body into a function the loop calls
```

Put the body in a function that the loop calls:

```haxe
// Before: edits inside the loop need a restart.
while (window.isOpen()) {
	player.move(input());
	draw(player);
}

// After: frame() is called again every frame, so edits to it take effect.
while (window.isOpen())
	frame();
```

This only comes up with a loop that lets the page run between frames, such as a raylib program
built with Asyncify. A plain `while` loop in JavaScript blocks the page, and nothing reloads.

A constructor only runs for new objects. A value it sets that you want to tune is better as a
static, which takes the new value when you edit it:

```haxe
// Before: editing 2.0 only changes enemies made after the reload.
public function new() {
	speed = 2.0;
}

// After: every enemy moves at the new speed on the next frame.
static var speed = 2.0;
function update(dt:Float) x += speed * dt;
```

### Closures keep their old body

A closure (a lambda or a local function) made before the reload runs the body it was made with.
Because a reload can't tell whether an old closure is still around, it reports every closure you
edit. Keep the lambda to a single call to a named function, and make your edits there:

```haxe
// Before: buttons made before the reload keep the old body.
button.onClick = () -> {
	score += 10;
	flash();
};

// After: the lambda only forwards, so edits to scored() take effect.
button.onClick = () -> scored();
```

Passing a method works too (`button.onClick = scored`). The lambda is the one to use when the
callback needs local variables, since it can pass them along (`file -> loaded(file, ship)`).

### Existing objects keep their field values

A reload gives existing objects the new methods. Beyond the cases in
[Objects get the new code](#objects-get-the-new-code), their fields keep the values they have:

- **A field you add without an initializer** is `undefined` on existing objects.
- **An edited initializer that isn't a literal, an enum's constant or worked out from
  constants**, such as `new Map()`, `width / 2` with a `width` that isn't `inline` or `final`,
  or `Moving(3)`, only applies to new objects.
- **A field whose type changed** keeps its value on existing objects.
- **Fields removed and added in a way that isn't one rename**, such as two removed and one
  added, or two with different types or initializers, aren't moved. The new names are
  `undefined` on existing objects, or their initializer when they have one.

To give existing objects a new value, set it from an `@:afterHotReload` function. It runs on
every reload, so take it out once the objects have the value:

```haxe
@:afterHotReload static function retarget() {
	for (enemy in enemies)
		enemy.target = new Point(0, 0);
}
```

### Endless loops

JavaScript runs one thing at a time, so a loop that never ends would hang the page, and the save
that fixes it would never load. After a reload, a loop that has run for 10 seconds without letting
the page continue is stopped with an error, which has the loop's line:

```
hotreload: loop: stopped after 10 s in a loop that did not end (the error has its line); edit it and save
Uncaught Error: hotreload: an endless loop, stopped
```

The fix then loads as any edit does. Until it does, the code's next calls are stopped sooner. Time
at a breakpoint hardly counts. The code the program started with has no limit, and neither has a
web worker. `-D hotreload_loop_limit=30` sets another number of seconds, and `0` turns it off and
leaves the loops as Haxe wrote them. Only Haxe's own loops (`while`, `do` and `for`) are watched,
not recursion or the code in a `js.Syntax.code`.

### Only reachable objects are updated

An object that no static leads to switches to the new class the first time one of its
methods is called. Until then it keeps the old class: `Std.isOfType` against the new class is
false for it, and its fields are as they were. An object whose methods are never called, such
as a plain data class, may never switch.

An enum value with arguments that no static leads to isn't made again. If you insert
constructors before its own, it can match the wrong `case`, and that is reported.

Keep the objects you care about in a static, or in something a static leads to, so that every
reload updates them right away:

```haxe
static var enemies:Array<Enemy> = [];
```

### What a hot build needs

- **JavaScript, ES6 or later.** `-lib hotreload-hx` sets `-D js-es=6`, and a hot build that
  forces it lower stops with an error. Native builds don't reload. See
  [hxcpp and cppia](#hxcpp-and-cppia).
- **One build per hxml.** A hot build stops with an error on `--next` or `--each`. Give each of
  your other builds its own hxml.
- **One bundle.** A web worker started from the same bundle reloads with the page. One built
  from a separate hxml isn't rebuilt or reloaded.

### When a reload fails

If something goes wrong during a reload, the program keeps running and the next save tries
again:

- An error in the new code that ends the page's loop doesn't end the session. A loop that asks for
  its next frame at the end of each one (`requestAnimationFrame(step)`) stops at the first error in
  a frame. The page stands still, on the state it had, and the loop goes on after the next reload.
  The frame that failed isn't undone: what it did before the error stays. Loops on `setTimeout`
  aren't restarted.
- A hook or callback that throws is reported. The other hooks still run and the reload
  continues.
- A new build that throws while loading (from a static initializer, for example) is thrown
  away, and the old code keeps running.
- A failure partway through the swap is reported. Save again to retry.

```
hotreload: frames: stopped by an error in a frame; edit it and save, and they go on
hotreload: frames: go on after the error
hotreload: hook: game.Level.rebuild failed (TypeError: cannot read properties of null)
hotreload: reload: cannot load /main.js (Error: bad init)
hotreload: reload: failed (TypeError: ...); save again to retry
```

### Asking whether a save is running

A script, an editor or an agent that can't see the page can ask the dev server:

```sh
curl 'localhost:8080/__hotreload_status?wait'
```

With `?wait`, the answer comes once the last save is built and the page has run it, or failed to. So
ask right after a save. It is JSON:

| Field               | What it has                                                                      |
| ------------------- | -------------------------------------------------------------------------------- |
| `ok`                | True when the last save is running without an error.                              |
| `state`             | `running`, or what went wrong (below).                                           |
| `message`           | The same as a sentence.                                                          |
| `built`, `running`  | The number of the latest build, and of the one the page runs.                    |
| `errors`            | The compiler's messages, or the page's errors with their stacks.                 |
| `notes`             | What the reload reset or couldn't bring in, as the page's console says it.       |
| `pages`             | How many pages are open.                                                         |

The states besides `running` are:

- `failed`: the last save doesn't compile.
- `refused`: the page couldn't load it, and runs the build before.
- `stopped`: an error in a frame ended the program's loop. The next reload goes on from there.
- `errors`: it runs, and there were errors nothing caught.
- `loaded`: it is loaded, and nothing was drawn since. The page is hidden, or doesn't draw frames.
- `no page`: it is built, and no page is open.
- `building` and `loading`: it isn't there yet. Without `?wait` these are common.

`running` tells that the code runs, not that it does what you meant. The state kept from before the
save may also hide a mistake, so load the page again once you are done.

## The dev server

```bash
haxe -lib hotreload-hx --run hotreload.DevServer [options] build.hxml
```

| Option                         | What it does                                                                   |
| ------------------------------ | ------------------------------------------------------------------------------ |
| `--port <n>`                   | The port to serve on. Defaults to 8080.                                        |
| `--mount /assets=../assets`    | Serves another directory at a URL path. Range requests are supported.          |
| `--watch ../lib/src`           | Also rebuilds when files there change, for a library you are editing.          |
| `--reload-define <name[=v]>`   | A define used only for the rebuilds, not the first build. The first save then compiles the whole program again. |
| `--no-compilation-server`      | Runs a separate `haxe` for each rebuild instead of a compilation server.       |
| `--sidecar <command>`          | Runs a command alongside the server, such as an HTTPS proxy.                    |
| `--log <file>`                 | Writes the server's output, and the builds', to a file.                        |
| `--cross-origin-isolated`      | Sends the headers for `SharedArrayBuffer`. See [Threads](#threads).            |
| `--stop-with-stdin`            | Stops the server when its standard input closes.                               |
| `--help`                       | Lists the options.                                                             |

Only your project's own source directories are watched, not the libraries it uses (including
a local `.haxelib/` repository). The startup output lists the directories it watches, and any
local libraries it leaves out. To work on a library and the program together, add its source
directory with `--watch`.

### Starting it from an hxml

You can also start the dev server from a macro. Then a plain `haxe watch.hxml` starts it, and
the hxml can sit alongside your other tooling:

```hxml
# watch.hxml
-lib hotreload-hx
--macro hotreload.DevServer.serve("build.hxml", {port: 8080, mounts: {"/assets": "assets"}})
```

`serve` takes these options: `port`, `mounts`, `watch`, `reloadDefines`, `compilationServer`,
`crossOriginIsolated`, `sidecars`, `background`, `log` and `restart`.

By default, the server runs until the `haxe` command ends, for example on Ctrl+C. With
`background: true`, it keeps running on its own and writes its output to
`.hotreload-<port>.log`. Stop it with:

```bash
haxe -lib hotreload-hx --macro "hotreload.DevServer.stop(8080)"
```

With `restart: true`, `serve` first stops a server that this project left running on the port.
It won't stop another project's server. Instead, it fails with a message naming that project.
Both `serve` and `stop` use `-D hotreload-port=<n>` when no port is given:

```hxml
-lib hotreload-hx
-D hotreload-port=8064
--macro hotreload.DevServer.serve("build.hxml", {background: true, restart: true})
```

### Sidecars

A sidecar is a command that starts once the server is up and stops when it stops:

```hxml
--macro hotreload.DevServer.serve("build.hxml", {sidecars: [["some-command", "arg"]]})
```

On the command line, it's `--sidecar '["some-command", "arg"]'`. In a sidecar's arguments,
`{port}` is the server's port and `{hotreload}` is this library's directory.

The sidecar's standard input is a pipe from the server, and the server closes it on shutdown.
A sidecar that hasn't exited 3 seconds after that is killed.

### HTTPS

On the machine you develop on, you don't need HTTPS. Browsers treat `http://localhost` as
secure, so WebGPU, service workers, the camera and the clipboard all work there. You need
HTTPS when you open the page from another device, such as a phone or a headset, because
`http://192.168.1.20:8080` isn't secure. The dev server can't serve HTTPS itself, since Haxe's
eval can't act as a TLS server, so a proxy in front of it does. Each of these runs as a
sidecar. You need a certificate the other device trusts, such as one made with
[mkcert](https://github.com/FiloSottile/mkcert).

**The proxy that comes with hotreload-hx** needs only Node:

```hxml
--macro hotreload.DevServer.serve("build.hxml", {sidecars: [["node", "{hotreload}/tools/tls-proxy.js", "--port", "8443", "--to", "{port}", "--cert", "cert.pem", "--key", "key.pem"]]})
```

(An hxml takes each argument on one line, so the macro can't be split.)

Open `https://<your machine>:8443/` on the other device. The certificate and key can also come
from the `TLS_CERT` and `TLS_KEY` environment variables.

**[Caddy](https://caddyserver.com/)** works too, with a `Caddyfile` like this one:

```
:8443 {
	tls cert.pem key.pem
	reverse_proxy localhost:8080
}
```

Run it as the sidecar `["caddy", "run", "--config", "Caddyfile"]`. Caddy doesn't stop when its
input closes, so the server kills it after 3 seconds.

**nginx in Docker** also works. Add `proxy_set_header X-Forwarded-For $remote_addr;` to its
`location` (see the note below). Killing `docker` doesn't stop the container, so the
container's command has to exit when its input closes. In Compose, set `stdin_open: true` and
use `command: ["sh", "-c", "nginx -g 'daemon off;' & cat > /dev/null; nginx -s stop"]`. Then
run the sidecar as `["docker", "compose", "run", "--rm", "tls"]`.

The dev server only lets this machine stop it (`DevServer.stop`). Through a proxy, every
request seems to come from this machine, so the dev server refuses to stop for a request that
carries `X-Forwarded-For`. The proxy above and Caddy add that header by themselves. nginx adds
it with the line given.

### Threads

A page can only use `SharedArrayBuffer`, which threaded wasm needs (such as an emscripten build
with `-pthread`), when it is cross-origin isolated. The dev server makes it so with
`--cross-origin-isolated`, or `crossOriginIsolated: true` in `serve`. It then sends these
headers with every file:

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

It's off by default because of what the second header costs. With it, the browser blocks
anything the page loads from another origin, such as a script, an image or a model from a CDN,
unless that server allows it (with CORS, or `Cross-Origin-Resource-Policy: cross-origin`). The
page's own files are fine. Nothing else needs these headers: WebGPU, WebGL, workers, audio and
wasm without threads all work without them.

## Node and web workers

A node program (node 22.3 or later) reloads too. Start the dev server as usual, then run the
program with `node` yourself. Instead of being served a page, the program asks the dev server
over HTTP for new builds. The program finds the server through the `HOTRELOAD_URL` environment
variable, which defaults to `http://localhost:8080/__hotreload`. You can also set the URL at
compile time with `-D hotreload-url=<url>`.

A web worker started from the same bundle (`new Worker("main.js")`) reloads along with the
page. A worker built from a separate hxml isn't rebuilt or reloaded.

## Debugging

Build with `-debug` to get source maps, and set breakpoints in your `.hx` files in the
browser's DevTools or VS Code. Each reload has its own source map, so breakpoints keep working
in the new code. The hello example includes a VS Code launch configuration for Chrome.

Reloaded code runs at full speed. Nothing is interpreted.

## Defines and metadata

| Define                   | What it does                                                                 |
| ------------------------ | ---------------------------------------------------------------------------- |
| `-D hotreload`           | Builds the program hot. The dev server adds it, so you rarely set it.        |
| `-D hotreload-port=<n>`  | The port `serve` and `stop` use when none is given. Defaults to 8080.        |
| `-D hotreload-url=<url>` | Where the program asks for new builds. See [Node and web workers](#node-and-web-workers). |

| Metadata             | Goes on                         | What it does                                       |
| -------------------- | ------------------------------- | -------------------------------------------------- |
| `@:resetOnHotReload` | a static var                    | Resets it to its initial value on every reload.    |
| `@:beforeHotReload`  | a static function, no arguments | Runs just before each reload, on the old code.     |
| `@:afterHotReload`   | a static function, no arguments | Runs just after each reload, on the new code.      |
| `@:hot`              | a static                        | Deprecated. Does nothing, and the build warns.     |

Haxe lists them, with their descriptions:

```bash
haxe -lib hotreload-hx --help-user-defines
haxe -lib hotreload-hx --help-user-metas
```

## How it works

On each reload, the program loads the new bundle next to the running one and switches over
between two frames:

1. The new classes replace the old ones, including the main class.
2. Statics are carried over, following the rules above.
3. Objects reachable from the statics are switched to the new classes in place. Renamed
   fields move, fields still at an edited initializer take the new one, new fields get their
   initializers, and enum values are rebuilt.
4. The old classes forward to the new ones. Any old code still in use, such as an old callback,
   ends up running the new code on the same data. An old object that nothing led to switches
   over in the same way as step 3 when one of its methods is first called. Each old class
   keeps a link to its new one, with what each reload changed, so an object left for several
   reloads still gets every change in order.

The program keeps a request to the dev server open (a long poll), and the dev server answers it
when a new build is ready. A reload starts as soon as the build is done.

## hxcpp and cppia

hotreload-hx used to reload native hxcpp builds as well, by loading the reloadable code as a
cppia script. That version is frozen on the
[`hxcpp`](https://github.com/whirlinggizmo/hotreload-hx/tree/hxcpp) branch. It worked when it
was frozen, but it gets no fixes or new features. Everything added since the split exists only on `main`:
late-bound static callbacks, kept enum constants, the reload messages, failure recovery, Map
and Set walking, and worker reloads.

Native support was dropped because cppia can never do what JavaScript can, and trying to keep
the two the same was holding the JavaScript version back:

- **Objects have a fixed layout.** In JavaScript an object is a dictionary, so a reload can give
  existing objects new methods and new fields in place. A cppia object belongs to the class
  that created it. A reload brings in new classes, and existing objects stay on the old ones
  until something rebuilds them and copies their state over.
- **The host can't be reloaded.** Everything compiled into the native host, including the main
  class, the standard library and other libraries, is fixed for the life of the program. Only
  the code in the script reloads. In JavaScript the whole bundle reloads.
- **References are typed.** The JavaScript reload walks the program's data and re-points
  functions and enum values wherever it finds them. Native code holds typed pointers, so much
  less can safely be changed.
- **Type changes are unsafe.** JavaScript accepts any value in any field, so a changed field
  type is handled when the reload runs. In cppia, changing the type of a field used across the
  host and the script means a crash or a full rebuild.

To work around these limits, the two-target version needed extra rules that JavaScript didn't:
statics had to be marked `@:hot` to keep their values, a callback had to be a lambda that
called a `@:hot` function, and the build warned about method references that native couldn't
follow. Dropping cppia
removed all of that.

At best, cppia can reload method bodies and new code in classes the script owns, with stricter
rules than JavaScript has. If native reload comes back, it will be a separate, narrower feature
with its own rules, not a copy of the JavaScript one.

## Working on hotreload-hx

```
src/hotreload/
  Builder.hx      the compile-time side: records what a reload needs to know
  Reloader.hx     the API the program uses
  JsSwap.hx       loads a new bundle and switches to it
  Hooks.hx        the reload hooks
  DevServer.hx    builds, serves and rebuilds
  FileWatch.hx    file watching for the dev server
tools/            tls-proxy.js, an HTTPS proxy to run as a sidecar
tests/behavior/   edits a running program and checks the results
tests/matrix/     one program put through many kinds of edits, for reading by hand
tests/scale/      reload time by program size
examples/hello/   the example above
```

Run `python3 tests/behavior/run.py` after a change. It exits with 1 if anything differs from
what's expected. To use a local clone, run `haxelib dev hotreload-hx <clone>`. GitHub Actions
runs the same tests on Linux, Windows and macOS with Haxe 4.3.7 for each push
([`.github/workflows/test.yml`](.github/workflows/test.yml)). It also runs them on Linux with
Haxe's nightly build, on each push and every Monday. That job can fail without failing the
run, since Haxe 5 isn't released yet.

## License

MIT. See [LICENSE](LICENSE).
