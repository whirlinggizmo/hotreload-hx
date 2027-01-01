package hotreload;

#if (js && hotreload)
import js.Syntax;

/**
	Provides the swap that makes a newly loaded bundle's classes the current ones.

	Each bundle registers its classes and enums as it loads (Reloader's `__init__`). The first
	bundle asks the DevServer for a newer one, a few times a second. It loads a newer bundle with
	`import()` beside itself. The swap then runs between two frames:

	1. The old code's `@:beforeHotReload` hooks run, then the main class's `beforeReload`.
	2. The statics' values move to the new classes, for every class alike. The build records
	   each class's statics' types and first values as written (`__hot_statics__`). A static
	   whose first value was edited keeps the new one. So does one marked `@:resetOnHotReload`.
	   A static whose type changed is carried over when it is still the same kind of value
	   (sameKind). Otherwise it keeps its first value. The rest are carried over. A new static
	   keeps its first value. A static the new code does not have is carried anyway, unused.
	   Haxe does not emit a static with no first value, so a class's JS cannot tell a removed
	   static from one never set. A function that is a method of the old code
	   (`onFrame = Guest.frame`) becomes the new code's. A `dynamic` static function that the
	   program replaced (`haxe.Log.trace = myTrace`) keeps the program's function, since the
	   build records each one's first function (`__hot_dynamic__`). One it left alone is the
	   new code's.
	3. The objects the statics hold are carried over. The walk covers arrays, maps and plain
	   objects. An object of an old class receives the new class's prototype, in place. It
	   stays the same object, so every reference to it stays valid. A renamed field's value
	   moves to the new name, a field still at an edited literal initializer takes the new
	   value (compareCode), and its new fields receive their initializers (migrate). An object
	   the walk does not reach is switched over the same way on the first call of one of its
	   methods. An enum value is made again from the new enum, by its constructor's
	   name. A constant with no arguments is already the new enum's, the same object. The new
	   bundle took the running bundle's constants as it loaded (adoptEnums).
	4. The old classes forward to the new ones. Their statics read and write the new classes'
	   statics. Their methods are the new code's. The first bundle's classes are re-pointed on
	   every swap too. The main class, and anything else from before the first reload, calls
	   through them, and a copied method would stay the second bundle's. Old code still around
	   (a callback) runs the new code, on the same state.
	   A bound method made before the reload (`addEventListener(CLICK, onClick)`) runs the new
	   code too. A hot build's `$bind` looks its method up on each call, and each old method
	   leads to its new one. A static function passed as a value
	   (`addEventListener("keydown", Game.onKey)`) also runs the new code. The build makes each
	   one a function that calls it. A swap keeps that function, as the new class's, and points
	   it to the new code. A closure made before the reload is not reached. It runs the code it
	   came from.
	5. The new code's `@:afterHotReload` hooks run, then the main class's `afterReload`.

	hotreload's own classes are excluded. Each bundle keeps its own.
**/
@:keep
class JsSwap {
	public static var reloaders:Array<Reloader> = [];

	/**
		Registers a bundle's classes and enums as it loads.

		@return  True if the bundle is a reload's, false for the first bundle.
	**/
	public static function register(self:Dynamic):Bool {
		var state:Dynamic = Syntax.code("globalThis.__hotreload || (globalThis.__hotreload = {bundles: [], version: {0}})", builtVersion());
		var bundle = {
			classes: Syntax.code("$hxClasses"),
			enums: Syntax.code("(typeof $hxEnums != 'undefined' ? $hxEnums : {})"),
			self: self,
			adopted: new Array<{value:Dynamic, index:Int}>(),
		};
		var bundles:Array<Dynamic> = state.bundles;
		bundles.push(bundle);
		if (state.loop == null)
			state.loop = loopCheck;
		if (bundles.length > 1) {
			adoptEnums(bundles[bundles.length - 2].enums, bundle.enums, bundle.adopted);
			return true;
		}
		pageId = Syntax.code("Math.random().toString(36).slice(2)");
		reports = Syntax.code("Promise.resolve()");
		state.note = (message:String) -> report("note", message);
		runs = builtVersion();
		report("loaded");
		watchErrors();
		watchFrames();
		Syntax.code("setTimeout({0}, 0)", poll);
		Syntax.code("setTimeout({0}, 0)", pollAssets);
		return false;
	}

	/**
		Records the newest bundle's statics' first values, where the build says a first value is
		worked out from constants only (`fixed`, Builder.isFixed).

		A swap compares them, so an edit to a constant counts as one to the statics it gives
		their first value (`static var speed = BASE * 2`), whose own text has not changed.
	**/
	public static function noteFirstValues() {
		var bundles:Array<Dynamic> = Syntax.code("globalThis.__hotreload.bundles");
		var classes:Dynamic = bundles[bundles.length - 1].classes;
		for (name in Reflect.fields(classes)) {
			var c:Dynamic = Reflect.field(classes, name);
			var infos:Dynamic = c == null ? null : c.__hot_statics__;
			if (infos == null)
				continue;
			for (key in Reflect.fields(infos)) {
				var info:Dynamic = Reflect.field(infos, key);
				if (info.fixed == true)
					info.first = Reflect.field(c, key);
			}
		}
	}

	/** The loops an error ended: each one's frame callback, and the id of its last request. **/
	static var endedFrames:Array<{callback:Dynamic, id:Int}> = [];

	/**
		Watches the page's frames, so that a loop an error ended goes on after the next reload.

		A loop that asks for its next frame at the end of each one (`requestAnimationFrame(step)`
		last in `step`) ends at the first error in a frame: no frame is asked for again, and the
		save that fixes the error would load into a page that stands still. The callback of a
		frame that threw without having asked for another is kept, and asked for again once a
		reload is done (resumeFrames). Only one that a frame asked for, as a loop's is: one asked
		for once, by an event's handler say, is not repeated. One the program cancels is dropped.
		The error itself is not caught, so a debugger stops where it was thrown.
	**/
	static function watchFrames() {
		Syntax.code("(() => {
			const request = globalThis.requestAnimationFrame, cancel = globalThis.cancelAnimationFrame;
			if (typeof request != 'function' || typeof cancel != 'function')
				return;
			let asked = 0, inFrame = false;
			globalThis.requestAnimationFrame = function(callback) {
				asked++;
				if (typeof callback != 'function')
					return request.call(globalThis, callback);
				const loop = inFrame;
				const id = request.call(globalThis, function(time) {
					const before = asked;
					let ended = true;
					inFrame = true;
					try {
						callback.call(this, time);
						ended = false;
						{2}();
					} finally {
						inFrame = false;
						if (ended && loop && asked == before)
							{0}(callback, id);
					}
				});
				return id;
			};
			globalThis.cancelAnimationFrame = function(id) {
				{1}(id);
				return cancel.call(globalThis, id);
			};
		})()", frameEnded, frameCancelled, frameDone);
	}

	// (These have no first values here: register sets them, before the program's statics are set.)

	/** Names this page to the DevServer. **/
	static var pageId:String;

	/** The build that runs: the one that loaded and was swapped in last. **/
	static var runs:Int;

	/** When it was, until frames are known to be drawn since. **/
	static var loadedAt:Null<Float>;

	/** What was said of an error since, each once. **/
	static var errorsSaid:Array<String>;

	/** The reports sent so far, one after another. **/
	static var reports:Dynamic;

	/**
		Tells the DevServer what became of a build, for its `/__hotreload_status` (Status).

		The reports go one after another, so they arrive in order. A server that doesn't take them
		(another one that speaks this protocol), or none, is no error.
	**/
	static function report(kind:String, ?text:String, ?version:Int) {
		if (kind == "loaded") {
			loadedAt = haxe.Timer.stamp();
			errorsSaid = [];
		}
		// (It goes in the address, which shouldn't be too long.)
		var said = {kind: kind, version: version == null ? runs : version, text: text == null ? null : text.substr(0, 2000)};
		reports = Syntax.code("{0}.then(() => fetch({1} + '_page?page=' + {2} + '&data=' + encodeURIComponent(JSON.stringify({3})), {cache: 'no-store'})).catch(() => {})",
			reports, statusUrl(), pageId, said);
	}

	/** Reports the page's errors that nothing catches, as its console does. They are only listened to. **/
	static function watchErrors() {
		if (!inBrowser())
			return;
		Syntax.code("globalThis.addEventListener('error', e => {0}(e.error != null ? e.error : e.message))", errorSeen);
		Syntax.code("globalThis.addEventListener('unhandledrejection', e => {0}(e.reason))", errorSeen);
	}

	static function errorSeen(e:Dynamic) {
		var text = describe(e);
		if (errorsSaid.length >= 20 || errorsSaid.indexOf(text) >= 0)
			return;
		errorsSaid.push(text);
		report("error", text);
	}

	/** An error's message and where it was thrown, without the page's address. **/
	static function describe(e:Dynamic):String {
		var text:String = Syntax.code("String({0} != null && {0}.stack ? ({0}.stack.includes(String({0}.message)) ? {0}.stack : {0} + '\\n' + {0}.stack) : {0})", e);
		if (Syntax.code("typeof location != 'undefined'"))
			text = text.split(Syntax.code("location.origin") + "/").join("");
		return text.split("\n").slice(0, 14).join("\n");
	}

	/** A frame ended without an error. A moment after a build loaded, one tells that the program goes on. **/
	static function frameDone()
		if (loadedAt != null && haxe.Timer.stamp() - loadedAt > 0.2) {
			loadedAt = null;
			report("frames");
		}

	static function frameEnded(callback:Dynamic, id:Int) {
		log("frames: stopped by an error in a frame; edit it and save, and they go on");
		report("stopped");
		endedFrames.push({callback: callback, id: id});
	}

	static function frameCancelled(id:Int)
		endedFrames = endedFrames.filter(f -> f.id != id);

	/** Asks again for the frames that an error ended, as the loops they belong to would have. **/
	static function resumeFrames() {
		var ended = endedFrames;
		endedFrames = [];
		if (ended.length == 0)
			return;
		log("frames: go on after the error");
		// (From a frame, so that each counts as a loop's again, and may fail again.)
		Syntax.code("requestAnimationFrame(() => { for (const f of {0}) requestAnimationFrame(f.callback); })", ended);
	}

	/** How long code may run after a reload without returning, in milliseconds, or 0 for any time. **/
	static var loopLimit:Float = {
		var s = haxe.macro.Compiler.getDefine("hotreload_loop_limit");
		s == null ? 10000 : Std.parseFloat(s) * 1000;
	};

	static var loopSince:Null<Float> = null;
	static var loopSpent = 0.0;
	static var loopStopped = -1;
	static var loopTurn:Dynamic;

	/**
		Stops an endless loop that a reload brought in, by throwing from it.

		A hot build's loops call this every 64th time around (Builder.guardLoops). JavaScript runs
		one thing at a time, so a loop that never ends would hang the page for good, and the fix
		would never load. The time counts from the first call until the event loop turns. A gap
		between two calls counts for at most 250 ms, so a breakpoint does not use it up. Once a
		version was stopped, its next frames are stopped sooner, until another version loads. The
		code the program started with has no limit, and neither has a worker.
	**/
	static function loopCheck() {
		var state:Dynamic = Syntax.code("globalThis.__hotreload");
		if (state.bundles.length < 2 || !(loopLimit > 0) || Syntax.code("typeof WorkerGlobalScope != 'undefined'"))
			return;
		var now:Float = Syntax.code("performance.now()");
		if (loopSince == null) {
			// (A message, as a page in the background has its timers held back.)
			if (loopTurn == null) {
				loopTurn = Syntax.code("new MessageChannel()");
				loopTurn.port1.onmessage = () -> loopSince = null;
				Syntax.code("if ({0}.port1.unref) { {0}.port1.unref(); {0}.port2.unref(); }", loopTurn);
			}
			loopTurn.port2.postMessage(0);
			loopSpent = 0;
		} else
			loopSpent += Math.min(now - loopSince, 250);
		loopSince = now;
		if (loopSpent < (loopStopped == state.version ? Math.min(loopLimit, 250) : loopLimit))
			return;
		if (loopStopped != state.version)
			log('loop: stopped after ${loopLimit / 1000} s in a loop that did not end (the error has its line); edit it and save');
		loopStopped = state.version;
		throw new js.lib.Error("hotreload: an endless loop, stopped");
	}

	/**
		Reports the functions a class lost that something may still hold: a static function passed
		as a value, or a method that was bound. Whatever holds one runs its old code.
	**/
	static function reportRemoved(name:String, o:Dynamic, n:Dynamic) {
		if (StringTools.startsWith(name, "hotreload."))
			return;
		inline function lost(from:Dynamic, to:Dynamic, mark:String)
			for (key in methods(from))
				if (key != "constructor" && Reflect.field(Reflect.field(from, key), mark) != null
					&& (to == null || Syntax.code("typeof {0}[{1}] != 'function'", to, key)))
					log('function: $name.$key is gone from the new code (anything that still holds it runs its old body)');
		lost(o, n, "__hot_impl__");
		if (o.prototype != null)
			lost(o.prototype, n == null ? null : n.prototype, "__id__");
	}

	/**
		Gives a newly loaded bundle the running bundle's enum constants that take no arguments.

		Runs before the new bundle's code. Each constant (`Sad`) keeps its object and receives
		its index in the new code. A value the reload does not reach, such as one a closure
		holds, still matches its case and equals the new code's constant. A value with
		arguments is a new object each time it is made, so it cannot be kept. A message
		reports a constructor with arguments whose index changed.

		@param old  The running bundle's enums, by name.
		@param neu  The new bundle's enums, by name.
		@param adopted  Receives each constant taken, with its index before, for a failed load to restore.
	**/
	static function adoptEnums(old:Dynamic, neu:Dynamic, adopted:Array<{value:Dynamic, index:Int}>) {
		for (name in Reflect.fields(neu)) {
			var o:Dynamic = Reflect.field(old, name);
			var n:Dynamic = Reflect.field(neu, name);
			if (o == null || o == n || o.__constructs__ == null || n.__constructs__ == null)
				continue;
			var was:Array<Dynamic> = o.__constructs__;
			var now:Array<Dynamic> = n.__constructs__;
			for (i in 0...now.length) {
				var ctor:String = now[i]._hx_name;
				var value:Dynamic = Reflect.field(o, ctor);
				if (value == null)
					continue;
				var made = Syntax.code("typeof {0} == 'function'", now[i]);
				if (made != Syntax.code("typeof {0} == 'function'", value))
					continue;
				if (!made) {
					adopted.push({value: value, index: value._hx_index});
					value._hx_index = i;
					Reflect.setField(n, ctor, value);
					now[i] = value;
				} else if (was.indexOf(value) != i)
					log('enum: $name.$ctor moved (index ${was.indexOf(value)} to $i, unreached values match another case)');
			}
		}
	}

	/**
		Returns this bundle's build number.

		The DevServer numbers builds from 0. It stamps each build's first line with its number,
		on the line that holds Haxe's comment, so no line moves.
	**/
	static function builtVersion():Int {
		var v:Null<Int> = Syntax.code("globalThis.__hotreload_built");
		return v == null ? 0 : v;
	}

	/**
		Returns whether the code runs in a page or in a web worker.

		The answer decides where to ask for a newer bundle and how to load one. A page or a
		worker asks the server it came from, and imports the bundle. A worker started from the
		hot bundle (`new Worker("main.js")`) reloads with the page, each on its own.
	**/
	static function inBrowser():Bool
		return Syntax.code("typeof document != 'undefined' || (typeof WorkerGlobalScope != 'undefined' && self instanceof WorkerGlobalScope)");

	static function statusUrl():String {
		#if hotreload_url
		return haxe.macro.Compiler.getDefine("hotreload_url");
		#else
		if (inBrowser())
			return "/__hotreload";
		var env:String = Syntax.code("(typeof process != 'undefined' && process.env.HOTRELOAD_URL) || null");
		return env != null ? env : "http://localhost:8080/__hotreload";
		#end
	}

	static var busy = false;

	/**
		Asks the DevServer for a build newer than the running one.

		The DevServer answers when there is one (a long poll), so a reload starts as soon as the
		build is done.
	**/
	static function poll() {
		var state:Dynamic = Syntax.code("globalThis.__hotreload");
		function ask() {
			if (busy)
				return;
			busy = true;
			Syntax.code("fetch({0} + '?since=' + {1} + '&page=' + {2}, {cache: 'no-store'}).then(r => r.json())", statusUrl(), state.version, pageId).then((info:Dynamic) -> {
				if (info.version <= state.version) {
					busy = false;
					Syntax.code("setTimeout({0}, 0)", ask);
					return;
				}
				state.version = info.version;
				var bundles:Array<Dynamic> = state.bundles;
				var before = bundles.length;
				report("reloading");
				load(info).then(_ -> {
					// A swap that throws partway leaves some classes swapped. Polling goes on,
					// so the next build swaps in from where this one stopped.
					if (bundles.length > before)
						try {
							runs = info.version;
							report("loaded");
							swap(bundles[bundles.length - 2], bundles[bundles.length - 1]);
						} catch (e:Dynamic) {
							report("refused", describe(e));
							log('reload: failed (${Std.string(e)}); save again to retry');
						}
					busy = false;
					Syntax.code("setTimeout({0}, 0)", ask);
				}, (e:Dynamic) -> {
					// A bundle that registered and then failed (a static initializer threw) is
					// dropped, and the enum constants it took get their indices back.
					if (bundles.length > before) {
						var failed:Dynamic = bundles.pop();
						for (a in (failed.adopted:Array<{value:Dynamic, index:Int}>))
							a.value._hx_index = a.index;
					}
					log('reload: cannot load ${info.url} ($e)');
					report("refused", describe(e), info.version);
					busy = false;
					Syntax.code("setTimeout({0}, 0)", ask);
				});
			}, (_:Dynamic) -> {
				// No DevServer yet, or none any more. Asks again in a while.
				busy = false;
				Syntax.code("setTimeout({0}, 1000)", ask);
			});
		}
		ask();
	}

	/**
		Asks the DevServer which served files changed, and tells the reloaders.

		This is a long poll of its own, so an asset never loads a bundle. The first answer only
		sets the starting point. Files changed before the program started were already loaded.
	**/
	static function pollAssets() {
		var known = -1;
		function ask() {
			Syntax.code("fetch({0} + '_assets?since=' + {1}, {cache: 'no-store'}).then(r => r.json())", statusUrl(), known).then((info:Dynamic) -> {
				var urls:Array<String> = info.urls;
				var first = known < 0;
				known = info.version;
				if (!first && urls.length > 0)
					for (r in reloaders)
						if (r.assetsChanged != null)
							try
								r.assetsChanged(urls)
							catch (e:Dynamic)
								log('assets: assetsChanged failed ($e)');
				Syntax.code("setTimeout({0}, 0)", ask);
			}, (_:Dynamic) -> Syntax.code("setTimeout({0}, 1000)", ask));
		}
		ask();
	}

	/**
		Runs the new bundle beside this one.

		A page imports it, under a new URL each time. Node's module cache ignores a URL's query
		for a CommonJS file (a plain .js), so in node the bundle is read and run as a script.
	**/
	static function load(info:Dynamic):Dynamic {
		if (inBrowser())
			return Syntax.code("import({0})", info.url + "?v=" + info.version);
		return Syntax.code("new Promise(resolve => { const fs = process.getBuiltinModule('fs'); (0, eval)(fs.readFileSync({0}, 'utf8') + '\\n//# sourceURL=' + {0} + '?v=' + {1}); resolve(null); })", info.file, info.version);
	}

	static function log(message:String) {
		Syntax.code("console.log({0})", "hotreload: " + message);
		// (The first bundle reports. A newer one says some of these as it loads.)
		Syntax.code("globalThis.__hotreload.note({0})", message);
	}

	/** Reports a reload hook, or a main class's callback, that threw. **/
	static function hookFailed(name:String, e:Dynamic)
		log('hook: $name failed (${Std.string(e)})');

	/** Makes the bundle `neu`'s classes the current ones, in place of `old`'s (see the class doc). **/
	static function swap(old:Dynamic, neu:Dynamic) {
		var start = haxe.Timer.stamp();
		var oldHooks:Dynamic = Reflect.field(old.classes, "hotreload.Hooks");
		if (oldHooks != null)
			oldHooks.runBefore(hookFailed);
		for (r in reloaders)
			if (r.beforeReload != null)
				try {
					r.beforeReload();
				} catch (e:Dynamic) {
					hookFailed("beforeReload", e);
				}

		// The classes both bundles have, and their methods, mapped old to new. The first
		// bundle's classes are included when it is not the old one. The main class, and
		// whatever else holds on to the first bundle's classes, calls through them. So they
		// forward to the new code directly, not through the bundles in between (which are released).
		var state:Dynamic = Syntax.code("globalThis.__hotreload");
		var first:Dynamic = state.bundles[0];
		var pairs:Array<{name:String, o:Dynamic, n:Dynamic, carry:Bool}> = [];
		var protos:Dynamic = Syntax.code("new Map()");
		var classes:Dynamic = Syntax.code("new Map()");
		var functions:Dynamic = Syntax.code("new Map()");
		for (name in Reflect.fields(neu.classes))
			for (from in (first == old || first == neu ? [old] : [old, first])) {
				var o:Dynamic = Reflect.field(from.classes, name);
				var n:Dynamic = Reflect.field(neu.classes, name);
				if (o == null || o == n || StringTools.startsWith(name, "hotreload."))
					continue;
				pairs.push({name: name, o: o, n: n, carry: from == old});
				classes.set(o, n);
				if (o.prototype != null && n.prototype != null)
					protos.set(o.prototype, n.prototype);
				// A `dynamic` static function the program may have replaced (Builder.dynamics) is
				// carried as a value, below. Its first function leads to the new one's.
				var firstO:Dynamic = Reflect.field(o, "__hot_dynamic__");
				var firstN:Dynamic = Reflect.field(n, "__hot_dynamic__");
				for (key in dynamics(o)) {
					var was:Dynamic = Reflect.field(firstO, key);
					var now:Dynamic = firstN == null ? null : Reflect.field(firstN, key);
					if (was != null && now != null && was.__hot_impl__ == null)
						functions.set(was, now);
				}
				for (key in methods(o))
					if (!isDynamic(o, key) && Syntax.code("typeof {0}[{1}] == 'function'", n, key)) {
						var was:Dynamic = Reflect.field(o, key);
						if (was.__hot_impl__ != null) {
							// A static function passed as a value (Builder.attach) stays the
							// same function, as the new code's, so the new code can remove it.
							var now:Dynamic = Reflect.field(n, key);
							was.__hot_impl__ = now.__hot_impl__ != null ? now.__hot_impl__ : now;
							Syntax.code("Object.defineProperty({0}, {1}, {value: {2}, writable: true, configurable: true})", n, key, was);
						} else
							functions.set(was, Reflect.field(n, key));
					}
				if (o.prototype != null && n.prototype != null)
					for (key in methods(o.prototype))
						if (key != "constructor" && Syntax.code("typeof {0}[{1}] == 'function'", n.prototype, key))
							functions.set(Reflect.field(o.prototype, key), Reflect.field(n.prototype, key));
			}

		for (name in Reflect.fields(old.classes))
			if (Reflect.field(old.classes, name) != null)
				reportRemoved(name, Reflect.field(old.classes, name), Reflect.field(neu.classes, name));

		// A bound method made before the reload (a hot build's `$bind`, Builder.lateBind)
		// follows each old method to the new one. The new one takes the old one's id, so
		// binding it again finds the same function. removeEventListener(CLICK, onClick) then
		// removes the listener added before the reload.
		Syntax.code("for (const [o, n] of {0}) { o.__hot_next__ = n; if (o.__id__ != null && n.__id__ == null) n.__id__ = o.__id__; }", functions);

		// What the edits to each class move on the objects made before (compareCode), by name.
		var changes:Dynamic = {};
		for (p in pairs)
			if (p.carry) {
				var moved = compareCode(p.name, Reflect.field(p.o, "__hot_code__"), Reflect.field(p.n, "__hot_code__"), old.enums, neu.enums);
				if (moved != null)
					Reflect.setField(changes, p.name, moved);
			}

		// Each old prototype leads to its new one, with what this reload moves. An object made
		// before is switched over by following them (migrate): by the walk below, or else on the
		// first call of one of its methods. The first bundle's prototypes lead past the bundles in
		// between, with what each of them moved. A link leads to the next bundle's prototype, so
		// a bundle in between stays in memory while an object of it has not been switched over.
		// A reload that moved nothing adds no step.
		var moved = Reflect.fields(changes).length > 0;
		for (p in pairs)
			if (p.o.prototype != null && p.n.prototype != null)
				Syntax.code("{ Object.defineProperty({1}, '__hot_class__', {value: {3}, configurable: true}); const was = Object.prototype.hasOwnProperty.call({0}, '__hot_link__') ? {0}.__hot_link__ : null; const steps = was ? was.steps : []; Object.defineProperty({0}, '__hot_link__', {value: {next: {1}, steps: {4} ? steps.concat([{2}]) : steps}, writable: true, configurable: true}); }",
					p.o.prototype, p.n.prototype, changes, p.name, moved);

		// The statics' values, and what they hold.
		var walker = new Walker(protos, classes, functions, old.enums, neu.enums, Reflect.field(neu.classes, "haxe.ds.EnumValueMap"));
		var kept = 0;
		var reset = 0;
		for (p in pairs) {
			if (!p.carry)
				continue; // The first bundle's statics already read the old bundle's.
			var was:Dynamic = Reflect.field(p.o, "__hot_statics__");
			var now:Dynamic = Reflect.field(p.n, "__hot_statics__");
			// A `dynamic` static function the program replaced keeps the program's function. One
			// it left alone is the new code's.
			var firstO:Dynamic = Reflect.field(p.o, "__hot_dynamic__");
			for (key in dynamics(p.o))
				if (isDynamic(p.n, key)) {
					var value:Dynamic = Reflect.field(p.o, key);
					if (Syntax.code("{0} !== {1}", value, Reflect.field(firstO, key))) {
						Reflect.setField(p.n, key, walker.visit(value));
						kept++;
					}
				}
			for (key in statics(p.o))
				if (!isMethod(p.n, key) && !isDynamic(p.n, key)) {
					var w:Dynamic = was == null ? null : Reflect.field(was, key);
					var n:Dynamic = now == null ? null : Reflect.field(now, key);
					var value:Dynamic = Reflect.field(p.o, key);
					var why = null;
					if (n != null && n.reset == true) {
						why = ""; // Every reload. Not reported.
					} else if (n != null && n.init != null && (w == null || w.init != n.init)) {
						why = 'initial value changed: ${w == null || w.text == null ? "none" : w.text} to ${n.text}';
					} else if (n != null && w != null && n.fixed == true && w.fixed == true && differs(w.first, n.first)) {
						// (Its own text is the same: a constant in it was edited.)
						why = 'initial value changed: ${n.text} is now ${Std.string(n.first)}, was ${Std.string(w.first)}';
					} else if (w != null && n != null && w.type != null && n.type != null && w.type != n.type) {
						// The new code declares another type. A value that still fits is carried over.
						if (sameKind(value, Reflect.field(p.n, key)))
							log('static: ${p.name}.$key kept (type changed: ${w.type} to ${n.type})');
						else
							why = 'type changed: ${w.type} to ${n.type}';
					}
					if (why != null) {
						// The new code's first value. A static with none is not emitted (Haxe also omits
						// a null first value), so it is set to null, not left undefined.
						if (!Syntax.code("Object.prototype.hasOwnProperty.call({0}, {1})", p.n, key))
							Reflect.setField(p.n, key, null);
						if (why != "")
							log('static: ${p.name}.$key reset ($why)');
						reset++;
						continue;
					}
					Reflect.setField(p.n, key, walker.visit(value));
					kept++;
				}
		}
		walker.finish();
		walker.sortEnumMaps();

		// The old classes forward to the new ones.
		for (p in pairs) {
			var n = p.n;
			for (key in statics(p.o))
				if (!isMethod(n, key) && !isDynamic(n, key))
					Syntax.code("Object.defineProperty({0}, {1}, {get: () => {2}[{1}], set: (v) => { {2}[{1}] = v; }, configurable: true, enumerable: true})",
						p.o, key, n);
			// A `dynamic` static function reads and writes the new class's, as a static does. It
			// stays not enumerable, as the method it was.
			for (key in dynamics(p.o))
				if (isDynamic(n, key))
					Syntax.code("Object.defineProperty({0}, {1}, {get: () => {2}[{1}], set: (v) => { {2}[{1}] = v; }, configurable: true, enumerable: false})",
						p.o, key, n);
			for (key in methods(p.o))
				if (!isDynamic(p.o, key) && Syntax.code("typeof {0}[{1}] == 'function'", n, key))
					Syntax.code("Object.defineProperty({0}, {1}, {value: {2}[{1}], writable: true, configurable: true})", p.o, key, n);
			// An old object's method switches it to the new class first (wrap).
			if (p.o.prototype != null && n.prototype != null)
				for (key in methods(p.o.prototype))
					if (key != "constructor" && Syntax.code("typeof {0}[{1}] == 'function'", n.prototype, key))
						Syntax.code("Object.defineProperty({0}, {1}, {value: {2}, writable: true, configurable: true})", p.o.prototype, key,
							wrap(key, Reflect.field(n.prototype, key), Reflect.field(p.o.prototype, key)));
		}

		// Only the current bundle is kept. The old one's code is released once nothing uses it.
		state.bundles = first == neu ? [neu] : [first, neu];

		var newHooks:Dynamic = Reflect.field(neu.classes, "hotreload.Hooks");
		if (newHooks != null)
			newHooks.runAfter(hookFailed);
		for (r in reloaders)
			if (r.afterReload != null)
				try {
					r.afterReload();
				} catch (e:Dynamic) {
					hookFailed("afterReload", e);
				}
		log('reload: done (${[for (p in pairs) if (p.carry) p].length} classes, $kept statics kept, $reset reset, ${walker.objects} objects, '
			+ '${Math.round((haxe.Timer.stamp() - start) * 1000)} ms)');
		resumeFrames();
	}

	/**
		Reports the edits to a class that a reload cannot bring in, and returns what it can move
		on the objects made before.

		The build records each class's code as hashes (`__hot_code__`, Builder's `CodeInfo`).
		A changed main is reported because it does not run again. A changed constructor is
		reported because objects made before the reload are not constructed again. A changed
		declared field type is reported because existing objects keep their values. A changed
		closure is reported because instances made before the reload keep the old body.

		A changed field initializer is reported too. When both the old and the new one are
		literals of the same kind, numbers, strings or booleans (`speed = 2.0` to `3.0`), or
		both constants of the same enum (`mood = Happy` to `Sad`), the objects still at the old
		value take the new one. An enum constant with no arguments is the same object in every
		bundle (adoptEnums), so the old one is found by identity. An enum abstract's constant
		is its value. This is the usual way to tune a value while the program runs, as with
		a static. Other objects keep their values.

		One field removed while one of the same type and the same initializer (or none) is added
		is taken for a rename, and the value moves to the new name. An editor's rename gives
		that. Other removals and additions are reported as a possible
		rename, since values are not moved.

		Closures are compared per method, as sets of hashes. A closure counts as changed only
		when as many hashes went as came, so an added closure is not taken for an edit.

		@param name  The class's full name.
		@param was  The running code's `__hot_code__`, or null.
		@param now  The new code's `__hot_code__`, or null.
		@param oldEnums  The running code's enums, by name.
		@param newEnums  The new code's enums, by name.
		@return  What moves (`retunes`, `renames`), for migrate, or null when nothing does.
	**/
	static function compareCode(name:String, was:Dynamic, now:Dynamic, oldEnums:Dynamic, newEnums:Dynamic):Dynamic {
		if (was == null || now == null)
			return null;
		if (was.main != null && now.main != null && was.main != now.main) {
			// Only inside main's own `while` loops: the loop keeps running the body it started with.
			var inLoops:Array<Dynamic> = [];
			var w:Dynamic = was.mainLoops, n:Dynamic = now.mainLoops;
			if (w != null && n != null && w.outside == n.outside && w.loops.length == n.loops.length)
				for (i in 0...(n.loops:Array<Dynamic>).length)
					if (w.loops[i].hash != n.loops[i].hash)
						inLoops.push(n.loops[i]);
			if (inLoops.length > 0)
				for (loop in inLoops)
					log('main: $name.main changed in the loop at ${loop.at} (a running loop keeps its old body); move the body into a function the loop calls');
			else
				log('main: $name.main changed (not run again); use an @:afterHotReload hook');
		}
		if (was.ctor != null && now.ctor != null && was.ctor != now.ctor)
			log('constructor: $name changed (existing objects not constructed again)');
		var retunes:Array<Dynamic> = [];
		var renames:Array<Dynamic> = [];
		var removed = [for (f in Reflect.fields(was.fields)) if (!Reflect.hasField(now.fields, f)) f];
		var added = [];
		for (f in Reflect.fields(now.fields)) {
			var w:Dynamic = Reflect.field(was.fields, f);
			var n:Dynamic = Reflect.field(now.fields, f);
			if (w == null) {
				added.push(f);
				continue;
			}
			if (w.type != "" && n.type != "" && w.type != n.type)
				log('field: $name.$f type changed (${w.type} to ${n.type}, existing objects keep their values)');
			// (Or the same text, `MAX_HP`, whose constant was edited.)
			if (n.init != "" && (w.init != n.init || (Reflect.hasField(w, "value") && Reflect.hasField(n, "value") && differs(w.value, n.value)))) {
				var kind:String = Syntax.code("typeof {0}", w.value);
				var from:Dynamic = null, to:Dynamic = null, found = false;
				if (Reflect.hasField(w, "value") && Reflect.hasField(n, "value") && (kind == "number" || kind == "string" || kind == "boolean")
					&& Syntax.code("typeof {0}", n.value) == kind) {
					from = w.value;
					to = n.value;
					found = true;
				} else if (w.ctor != null && n.ctor != null && w.enumName == n.enumName) {
					var before:Dynamic = Reflect.field(oldEnums, w.enumName), after:Dynamic = Reflect.field(newEnums, n.enumName);
					from = before == null ? null : Reflect.field(before, w.ctor);
					to = after == null ? null : Reflect.field(after, n.ctor);
					found = from != null && to != null;
				}
				if (found) {
					var fromText = w.text != null ? w.text : haxe.Json.stringify(from), toText = n.text != null ? n.text : haxe.Json.stringify(to);
					if (fromText == toText) {
						fromText = haxe.Json.stringify(from);
						toText = haxe.Json.stringify(to);
					}
					log('field: $name.$f initializer changed ($fromText to $toText, existing objects at $fromText take $toText)');
					retunes.push({field: f, from: from, to: to});
				} else
					log('field: $name.$f initializer changed (existing objects keep their values)');
			}
		}
		if (removed.length == 1 && added.length == 1) {
			var w:Dynamic = Reflect.field(was.fields, removed[0]);
			var n:Dynamic = Reflect.field(now.fields, added[0]);
			// (By the type Haxe has, so `var mana = 5` to `var energy = 5` is one, and with the same
			// first value, so a field removed and an unrelated one added is not.)
			if (w.typed != null && w.typed == n.typed && w.init == n.init) {
				log('field: $name.${removed[0]} renamed to $name.${added[0]} (values moved)');
				renames.push({from: removed[0], to: added[0]});
				removed = added = [];
			}
		}
		if (removed.length > 0 && added.length > 0)
			log('field: ${[for (f in removed) '$name.$f'].join(", ")} removed, ${[for (f in added) '$name.$f'].join(", ")} added (values not moved)');
		for (method in Reflect.fields(now.closures)) {
			var before:Array<Dynamic> = Reflect.field(was.closures, method);
			if (before == null)
				continue;
			var gone = [for (c in before) c.hash];
			var came = [];
			for (c in (Reflect.field(now.closures, method):Array<Dynamic>))
				if (!gone.remove(c.hash))
					came.push(c);
			if (came.length == gone.length)
				for (c in came)
					log('closure: ${c.at} changed (in $name.$method, ones made before the reload run the old body)');
		}
		return retunes.length == 0 && renames.length == 0 ? null : {retunes: retunes, renames: renames};
	}

	/**
		Switches an object made before a reload to its class's newest code.

		It follows the links from the object's old prototype (`__hot_link__`, set by each swap)
		to the newest one. It applies what each reload in between moved, in order, for each
		class from the object's own up: a renamed field's value moves to the new name, and a
		field still at an edited literal initializer takes the new value. Then the fields the
		new code added receive their initializers.

		The swap always runs in the first bundle, which stays loaded, so this function (and
		the methods `wrap` makes) keep no other bundle's code.

		@return  False for anything that is not an object of an old class.
	**/
	public static function migrate(o:Dynamic):Bool {
		return Syntax.code("(o => {
			if (o == null || (typeof o != 'object' && typeof o != 'function')) return false;
			const own = Object.prototype.hasOwnProperty;
			let p = Object.getPrototypeOf(o);
			if (p == null || !own.call(p, '__hot_link__')) return false;
			const steps = [];
			while (p != null && own.call(p, '__hot_link__')) { const link = p.__hot_link__; for (const s of link.steps) steps.push(s); p = link.next; }
			Object.setPrototypeOf(o, p);
			for (const step of steps)
				for (let q = p; q != null && q !== Object.prototype; q = Object.getPrototypeOf(q)) {
					const c = own.call(q, '__hot_class__') && own.call(step, q.__hot_class__) ? step[q.__hot_class__] : null;
					if (c == null) continue;
					for (const r of c.renames) if (own.call(o, r.from) && !own.call(o, r.to)) { o[r.to] = o[r.from]; delete o[r.from]; }
					for (const r of c.retunes) if (own.call(o, r.field) && o[r.field] === r.from) o[r.field] = r.to;
				}
			for (let q = p; q != null && q !== Object.prototype; q = Object.getPrototypeOf(q))
				for (const k of Object.getOwnPropertyNames(q))
					if (k.startsWith('__hot_init_') && typeof q[k] == 'function') q[k].call(o);
			return true;
		})({0})", o);
	}

	/**
		Makes an old class's method: it switches the object it is called on to the newest code
		(migrate), and runs the newest method. A call on anything else, or with no object, runs
		`fallback`, the method that replaced this one. After the first call, the object no longer
		comes here.

		It takes the id of the method it replaces (`replaced`), so a hot build's `$bind` of it
		finds the bound method made before the reload. `removeEventListener(CLICK, onClick)` on
		an object not yet switched over then removes the listener added before.
	**/
	static function wrap(key:String, fallback:Dynamic, replaced:Dynamic):Dynamic {
		return Syntax.code("((migrate, key, fallback, replaced) => {
			const w = function(...a) {
				if (migrate(this)) { const f = this[key]; if (typeof f == 'function' && f !== w) return f.apply(this, a); }
				return fallback.apply(this, a);
			};
			if (replaced != null && replaced.__id__ != null) w.__id__ = replaced.__id__;
			return w;
		})({0}, {1}, {2}, {3})", migrate, key, fallback, replaced);
	}

	/** Returns whether two first values, both numbers, strings or booleans, are not the same. **/
	static function differs(a:Dynamic, b:Dynamic):Bool
		return Syntax.code("typeof {0} == typeof {1} && (typeof {0} == 'number' || typeof {0} == 'string' || typeof {0} == 'boolean') && !Object.is({0}, {1})", a, b);

	/**
		Returns whether a value of one type can be carried over to another.

		It can when both are the same kind of value, or when the new type has no first value
		(null). This is the rule for a static whose type changed.
	**/
	static function sameKind(old:Dynamic, fresh:Dynamic):Bool {
		var o = kind(old), f = kind(fresh);
		if (f == "null")
			return o == "null" || o == "object" || o == "string";
		return o == f || o == "null";
	}

	static function kind(v:Dynamic):String {
		return switch (Type.typeof(v)) {
			case TNull: "null";
			case TInt | TFloat: "number";
			case TBool: "bool";
			case TFunction: "function";
			case TClass(c) if (c == String): "string";
			default: "object";
		}
	}

	/** Returns a class's (or prototype's) own methods, its functions that are not enumerable. **/
	static function methods(o:Dynamic):Array<String>
		return Syntax.code("Object.getOwnPropertyNames({0}).filter(k => { const d = Object.getOwnPropertyDescriptor({0}, k); return d && !d.enumerable && typeof d.value == 'function' && k != 'length' && k != 'name' && k != 'prototype' && !k.startsWith('__'); })", o);

	/** Returns a class's statics, its own enumerable properties, excluding Haxe's own (`__name__`). **/
	static function statics(o:Dynamic):Array<String>
		return Syntax.code("Object.keys({0}).filter(k => !k.startsWith('__'))", o);

	/** Returns a class's `dynamic` static functions, which the program can replace (Builder.dynamics). **/
	static function dynamics(o:Dynamic):Array<String>
		return Syntax.code("(() => { const d = Object.prototype.hasOwnProperty.call({0}, '__hot_dynamic__') ? {0}.__hot_dynamic__ : null; return d ? Object.keys(d) : []; })()", o);

	/** Returns whether a class has a `dynamic` static function by that name. **/
	static function isDynamic(o:Dynamic, key:String):Bool
		return dynamics(o).indexOf(key) >= 0;

	/** Returns whether a class has a method by that name (and so no static). **/
	static function isMethod(o:Dynamic, key:String):Bool
		return Syntax.code("(() => { const d = Object.getOwnPropertyDescriptor({0}, {1}); return d != null && !d.enumerable && typeof d.value == 'function'; })()", o, key);
}

/**
	Represents the walk that carries the statics' values over.

	Objects are re-prototyped in place, enum values are made again, and methods are re-pointed.
**/
private class Walker {
	var protos:Dynamic;
	var classes:Dynamic;
	var functions:Dynamic;
	var oldEnums:Dynamic;
	var newEnums:Dynamic;
	var enumMapClass:Dynamic;
	var enumMaps:Array<Dynamic> = [];
	var seen:Dynamic = Syntax.code("new Map()");
	var pending:Array<Dynamic> = [];
	var knownProtos:Dynamic = Syntax.code("new Set()");

	public var objects = 0;

	public function new(protos, classes, functions, oldEnums, newEnums, enumMapClass) {
		this.enumMapClass = enumMapClass;
		this.protos = protos;
		this.classes = classes;
		this.functions = functions;
		this.oldEnums = oldEnums;
		this.newEnums = newEnums;
		Syntax.code("for (const [o, n] of {0}) { {1}.add(o); {1}.add(n); }", protos, knownProtos);
	}

	public function visit(v:Dynamic):Dynamic {
		var type:String = Syntax.code("typeof {0}", v);
		if (v == null || (type != "object" && type != "function"))
			return v;
		if (type == "function") {
			if (classes.has(v))
				return classes.get(v);
			if (functions.has(v))
				return functions.get(v);
			return v; // A closure. It runs the code it came from.
		}
		if (seen.has(v))
			return seen.get(v);
		if (Syntax.code("typeof {0}.__enum__ == 'string' && typeof {0}._hx_index == 'number'", v))
			return enumValue(v);
		if (!walkable(v)) {
			seen.set(v, v);
			return v;
		}
		seen.set(v, v);
		var proto:Dynamic = Syntax.code("Object.getPrototypeOf({0})", v);
		if (protos.has(proto)) {
			// The new class, what the edits move, and the new fields' initializers.
			JsSwap.migrate(v);
			objects++;
		}
		pending.push(v);
		return v;
	}

	/** Walks what the visited objects hold, with a queue rather than recursion. **/
	public function finish() {
		while (pending.length > 0) {
			var v:Dynamic = pending.pop();
			if (Syntax.code("Array.isArray({0})", v)) {
				var a:Array<Dynamic> = v;
				for (i in 0...a.length)
					a[i] = visit(a[i]);
			} else if (Syntax.code("{0} instanceof Map", v)) {
				// The keys too: an object's new fields, an enum value made again
				Syntax.code("{ const entries = Array.from({0}); {0}.clear(); for (const [k, x] of entries) {0}.set({1}(k), {1}(x)); }", v, visit);
			} else if (Syntax.code("{0} instanceof Set", v)) {
				Syntax.code("{ const items = Array.from({0}); {0}.clear(); for (const x of items) {0}.add({1}(x)); }", v, visit);
			} else {
				if (enumMapClass != null && Syntax.code("{0} instanceof {1}", v, enumMapClass))
					enumMaps.push(v);
				var keys:Array<String> = Syntax.code("Object.keys({0})", v);
				for (k in keys) {
					if (k == "hx__closures__")
						continue;
					var x:Dynamic = Syntax.code("{0}[{1}]", v, k);
					var y:Dynamic = visit(x);
					if (y != x)
						Syntax.code("{0}[{1}] = {2}", v, k, y);
				}
			}
		}
	}
	/**
		Sorts again each enum-keyed map the walk reached (`Map<Mood, T>`, an EnumValueMap).

		Such a map is a tree ordered by constructor index. Its keys now have the new code's
		indices, so its entries are inserted again in a cleared tree.
	**/
	public function sortEnumMaps() {
		for (m in enumMaps)
			Syntax.code("{ const entries = []; const walk = n => { if (n == null) return; walk(n.left); entries.push([n.key, n.value]); walk(n.right); }; walk({0}.root); {0}.root = null; for (const [k, x] of entries) {0}.set(k, x); }", m);
	}


	/**
		Returns whether a value is worth walking into.

		Arrays, maps, plain objects and Haxe classes' objects are. The page's objects and the
		engine's buffers are not.
	**/
	function walkable(v:Dynamic):Bool {
		if (Syntax.code("Array.isArray({0}) || {0} instanceof Map || {0} instanceof Set", v))
			return true;
		if (Syntax.code("ArrayBuffer.isView({0}) || {0} instanceof ArrayBuffer || {0} === globalThis", v))
			return false;
		var proto:Dynamic = Syntax.code("Object.getPrototypeOf({0})", v);
		if (proto == null || proto == Syntax.code("Object.prototype"))
			return true;
		var p = proto;
		while (p != null) {
			if (knownProtos.has(p))
				return true;
			p = Syntax.code("Object.getPrototypeOf({0})", p);
		}
		return false;
	}

	/** Returns an enum value made again from the new enum, by its constructor's name. **/
	function enumValue(v:Dynamic):Dynamic {
		var name:String = v.__enum__;
		var oldEnum:Dynamic = Reflect.field(oldEnums, name);
		var newEnum:Dynamic = Reflect.field(newEnums, name);
		// A constant with no arguments is already the new enum's (JsSwap.adoptEnums).
		if (oldEnum == null || newEnum == null || oldEnum == newEnum || (v._hx_name != null && Reflect.field(newEnum, v._hx_name) == v)) {
			seen.set(v, v);
			return v;
		}
		var constructs:Array<Dynamic> = oldEnum.__constructs__;
		var ctor:String = constructs[v._hx_index]._hx_name;
		var made:Dynamic = Reflect.field(newEnum, ctor);
		if (made == null) {
			@:privateAccess JsSwap.log('enum: $name.$ctor removed from the new code (old value kept)');
			seen.set(v, v);
			return v;
		}
		var result:Dynamic = made;
		if (Syntax.code("typeof {0} == 'function'", made)) {
			var params:Array<String> = made.__params__;
			result = Syntax.code("{0}.apply(null, {1})", made, [for (p in params) visit(Reflect.field(v, p))]);
		}
		seen.set(v, result);
		// A new value met again is already the new enum's, so it is not made again.
		seen.set(result, result);
		return result;
	}
}
#end
