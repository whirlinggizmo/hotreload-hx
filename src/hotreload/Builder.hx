package hotreload;

#if macro
import haxe.io.Path;
import haxe.macro.Compiler;
import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;
import sys.FileSystem;

using Lambda;
using StringTools;
using haxe.macro.Tools;

/** One static function passed as a value: the class and name it belongs to, and where it was passed. **/
typedef StaticUse = {target:String, cls:String, name:String, file:String, min:Int, max:Int};

/** A file's size and modification time, which tell whether it changed since a build. **/
typedef Stamp = {file:String, mtime:Float, size:Int};

/**
	A source file's finds (Builder.findStaticValues), with the stamps of the file and of the files
	its typed code depends on.
**/
typedef FileUses = {mtime:Float, size:Int, uses:Array<StaticUse>, deps:Array<Stamp>};

/**
	A class's reload data, as `Builder.collect` keeps it between builds: what is added to its
	line in the output, the instance fields whose initializers are taken, and where `@:hot` is
	written, to warn about. `constants` has what it found of the fields whose first values are
	worked out from constants, when there are any: an edit to another file can change those, so
	they are compared before a kept record is used (`Builder.sameConstants`).
**/
typedef ClassRecord = {js:String, lines:Array<String>, inits:Array<String>, hot:Array<{file:String, min:Int, max:Int}>,
	constants:Array<{field:String, isStatic:Bool, found:String}>};

/** A source file's classes' records (`Builder.collect`), with the file's stamp. **/
typedef FileRecords = {mtime:Float, size:Int, classes:Map<String, ClassRecord>};

private enum Mode {
	Off;
	Js;       // A hot build (-D hotreload), which hotreload.DevServer serves and rebuilds.
	JsReload; // A reload's build, which the DevServer starts (the files that changed are listed), or -D hotreload_reload.
}
#end

/**
	Provides the macros that make a JS build hot.

	A build is hot with `--macro hotreload.Builder.init()` (which `-lib hotreload-hx` adds) and
	`-D hotreload`, on a JS target. Without the define the macro does nothing. The same sources
	then build one ordinary program, and the reload metadata is ignored.

	A hot build reloads whole. The page loads the new bundle beside the old one, and the
	reloader (Reloader, JsSwap) makes the new bundle's classes the current ones, objects
	included. Every static keeps its value, except one whose first value was edited (it starts
	over from the new value) and one marked `@:resetOnHotReload`.

	The main class is the one class built by a macro (`buildMain`). Its `main` gets a guard
	that keeps a reloaded bundle's `main` from running again. Every other class is read after
	typing (`collect`), since a build macro on each class breaks classes that import each
	other's statics in Haxe 4. For each class, the output gets its statics' types and first
	values as written (`__hot_statics__`), the code a reload compares (`__hot_code__`) and its
	reload hooks (`__hot_hooks__`). A generated class holds the field initializers, from which
	the new fields of an object a reload carries over start. The output's `$bind` is replaced
	with one that follows a bound method to its new code, and the same is done for a static
	function passed as a value. The macro also records, for the DevServer, how to build the
	bundle again.
**/
class Builder {
	#if macro
	static var mode = Off;
	static var mainClass:String;
	/** The project's own class paths, which hold its code and are watched. **/
	static var projectDirs:Array<String> = [];

	/** The class paths inside the project's directory excluded from it (its local repository's libraries). **/
	static var excludedDirs:Array<String> = [];

	/** The main class's file, found from the class paths. **/
	static var mainFile:String;

	static var configured = false;

	/** Whether this build's types were read, after typing. **/
	static var typed = false;

	public static function init() {
		// Once per build, however many times the build names the library.
		if (Context.defined("hotreload_initialized"))
			return;
		Compiler.define("hotreload_initialized");
		registerDocs();
		// A compilation server keeps a macro's statics from one build to the next.
		mode = Off;
		mainClass = null;
		projectDirs = [];
		mainFile = null;
		configured = false;
		staticValues = null;
		attachments = null;
		dynamics = null;
		typed = false;
		fileNames = null;
		std = null;
		own = null;
		if (!Context.defined("hotreload"))
			return;
		if (!Context.defined("js")) {
			// (An init macro's warning is not shown.)
			Sys.stderr().writeString("hotreload: build: not hot (only a JS build reloads)\n");
			Sys.stderr().flush();
			return;
		}
		// (The DevServer's first build has the same defines as its rebuilds, and an empty list.)
		mode = Context.defined("hotreload_reload") || changedFiles().keys().hasNext() ? JsReload : Js;
		invalidate();
		initJs();
		// Nothing the program calls refers to the hooks' class. A reload finds it by name in
		// each bundle (`JsSwap`), so every hot build loads it. (`Compiler.include` takes a
		// package, not a module.)
		Context.onAfterInitMacros(() -> Context.getModule("hotreload.Hooks"));
		if (mainClass != null)
			Compiler.addMetadata("@:build(hotreload.Builder.buildMain())", mainClass);
	}

	/**
		Registers the library's defines and metadata with the compiler.

		The registration is for documentation only. `haxe --help-user-defines` and
		`--help-user-metas` list them, and an editor shows their docs. The defines the dev server
		passes to its own builds are not registered.
	**/
	static function registerDocs() {
		var source = "hotreload-hx";
		Compiler.registerCustomDefine({
			define: "hotreload",
			doc: "Builds the program hot, so that it reloads as its sources change. The dev server adds it.",
			platforms: [Js]
		}, source);
		Compiler.registerCustomDefine({
			define: "hotreload-port",
			doc: "The port that DevServer.serve and DevServer.stop use when none is given. Defaults to 8080.",
			params: ["port"]
		}, source);
		Compiler.registerCustomDefine({
			define: "hotreload-url",
			doc: "The URL where a hot build requests new builds. Defaults to HOTRELOAD_URL in node, and to the page's own server in a browser.",
			params: ["url"],
			platforms: [Js]
		}, source);
		Compiler.registerCustomMetadata({
			metadata: ":resetOnHotReload",
			doc: "Resets a static var to its initial value on every reload.",
			targets: [ClassField],
			platforms: [Js]
		}, source);
		Compiler.registerCustomMetadata({
			metadata: ":beforeHotReload",
			doc: "Runs a static function with no parameters just before each reload, on the old code.",
			targets: [ClassField],
			platforms: [Js]
		}, source);
		Compiler.registerCustomMetadata({
			metadata: ":afterHotReload",
			doc: "Runs a static function with no parameters just after each reload, on the new code.",
			targets: [ClassField],
			platforms: [Js]
		}, source);
		Compiler.registerCustomMetadata({
			metadata: ":hot",
			doc: "Deprecated. Has no effect, since every static keeps its value across a reload.",
			targets: [ClassField],
			platforms: [Js]
		}, source);
	}

	static function invalidate() {
		if (!Context.defined("hotreload_invalidate"))
			return;
		var list = try sys.io.File.getContent(Context.definedValue("hotreload_invalidate")) catch (_) "";
		var files = [for (f in list.split("\n")) if (f != "") f];
		if (files.length > 0)
			try haxe.macro.CompilationServer.invalidateFiles(files) catch (_) {}
	}

	static function initJs() {
		// A reload's swap fails on ES5 output ("newHooks.runAfter is not a function"). js-es
		// cannot be set from here, because the compiler has already read it (an ES5
		// constructor's `this` before `super()` would stay). The library's extraParams.hxml
		// sets it on the command line instead.
		var es = Context.definedValue("js-es");
		if (es == null || Std.parseInt(es) == null || Std.parseInt(es) < 6)
			Context.fatalError("hotreload: a hot JS build needs -D js-es=6 (-lib hotreload-hx sets it; something set it lower)", Context.currentPos());
		var args = Sys.args();
		var js = null;
		var i = 0;
		while (i < args.length) {
			switch (args[i]) {
				case "-main" | "--main" | "-m":
					mainClass = args[i + 1];
				case "-js" | "--js":
					js = args[i + 1];
			}
			i++;
		}
		if (mode == Js && (args.contains("--next") || args.contains("--each")))
			Context.fatalError("hotreload: a hot build is one build: take --next and --each out of its hxml", Context.currentPos());
		var cwd = Path.addTrailingSlash(Sys.getCwd());
		findProject(args, cwd);
		var path = Context.defined("hotreload_config") ? Context.definedValue("hotreload_config") : absolute(cwd, js) + ".hotreload.json";
		var output = absolute(cwd, js);
		usesCache = Path.join([Path.directory(output), ".hotreload-statics.json"]);
		recordsCache = Path.join([Path.directory(output), ".hotreload-classes"]);
		Context.onAfterGenerate(() -> {
			if (!FileSystem.exists(output))
				return;
			var text = sys.io.File.getContent(output);
			var changed = guardLoops(attach(lateBind(text)));
			if (changed != text)
				sys.io.File.saveContent(output, changed);
		});
		Context.onAfterTyping(types -> {
			// (Called again with the class collect defines.)
			if (typed)
				return;
			typed = true;
			findStaticValues(types);
			collect(types);
			if (configured)
				return;
			configured = true;
			// (A reload's build writes the config too when asked. The DevServer watches its class
			// paths, which an edited hxml changes.)
			if (mode == JsReload && !Context.defined("hotreload_config"))
				return;

			var config:JsConfig = {
				cwd: cwd,
				args: [for (a in args) a],
				dirs: projectDirs,
				excluded: excludedDirs,
				js: Path.normalize(absolute(cwd, js)),
				mainClass: mainClass,
			};
			// (The output's directory may not exist yet. The compiler creates it later.)
			if (!sys.FileSystem.exists(Path.directory(path)))
				sys.FileSystem.createDirectory(Path.directory(path));
			sys.io.File.saveContent(path, haxe.Json.stringify(config, "\t"));
		});
	}

	/**
		The `$bind` function of a hot JS build.

		It looks up the method each time it is called, so a bound method made before a reload
		runs the new code.
	**/
	static inline var LATE_BIND = "function $bind(o,m) { if( m == null ) return null; if( m.__id__ == null ) m.__id__ = $global.$haxeUID++; var f; "
		+ "if( o.hx__closures__ == null ) o.hx__closures__ = {}; else f = o.hx__closures__[m.__id__]; if( f == null ) { "
		+ "f = function() { var g = f.method; while( g.__hot_next__ != null ) g = f.method = g.__hot_next__; return g.apply(o,arguments); }; "
		+ "f.method = m; o.hx__closures__[m.__id__] = f; } return f; }";

	/**
		Replaces the output's `$bind` with one that follows a bound method to its newest code.

		A bound method (`addEventListener(CLICK, onClick)`) is Haxe's `$bind`, which binds the
		method as it is (`m.bind(o)`). One made before a reload would run the old code. The
		replacement follows the method through `__hot_next__`, which a swap sets (JsSwap). It
		stays on the original's single line, so no line moves for the source map. A bundle with
		no bound method has no `$bind`, and is left unchanged.
	**/
	static function lateBind(text:String):String {
		var start = text.indexOf("\nfunction $bind(o,m) {");
		if (start < 0)
			return text;
		var end = text.indexOf("\n", start + 1);
		if (end < 0)
			end = text.length;
		if (text.substring(start + 1, end) == LATE_BIND)
			return text;
		return text.substring(0, start + 1) + LATE_BIND + text.substring(end);
	}


	/**
		Finds the project's own class paths and the main class's file.

		The project's own class paths are those inside its directory. The standard library's
		and a haxelib's are not, and neither is a local repository's (`.haxelib/`), even though
		it is inside the directory. Without any, the main class's directory is used. The
		project's sources are watched.
	**/
	static function findProject(args:Array<String>, cwd:String) {
		mainFile = try Path.normalize(FileSystem.absolutePath(Context.resolvePath(mainClass.replace(".", "/") + ".hx"))) catch (_) null;
		var dirs = [];
		var excluded = [];
		// (Normalized like the class paths, so a Windows directory's backslashes still match.)
		var root = Path.removeTrailingSlashes(Path.normalize(cwd));
		var j = 0;
		while (j < args.length) {
			if ((args[j] == "-cp" || args[j] == "-p" || args[j] == "--class-path") && j + 1 < args.length) {
				var dir = Path.removeTrailingSlashes(Path.normalize(absolute(cwd, args[j + 1])));
				var library = (dir + "/").contains("/.haxelib/");
				var inside = dir == root || dir.startsWith(root + "/");
				if (inside && FileSystem.exists(dir) && !dirs.contains(dir) && !excluded.contains(dir))
					(library ? excluded : dirs).push(dir);
			}
			j++;
		}
		if (dirs.length == 0 && mainFile != null)
			dirs.push(Path.directory(mainFile));
		projectDirs = dirs;
		excludedDirs = excluded;
	}

	/**
		The static functions passed as values (`addEventListener("keydown", Game.onKey)`), by
		their classes' JS names.

		Each holds the position of its first use, reported when its class is not found in the
		output. findStaticValues fills it, and attach makes each function late-bound.
	**/
	static var staticValues:Map<String, {cls:String, names:Map<String, Position>}>;

	/** The file the finds are kept in between builds, beside the output. **/
	static var usesCache:String;

	/** The finds of the file being walked. **/
	static var currentUses:Array<StaticUse>;

	/** The files of the classes that the file being walked refers to statically. **/
	static var currentDeps:Map<String, Bool>;

	/**
		Finds the static functions the code passes as values, anywhere but in the standard
		library and this one.

		attach makes them late-bound. A method of an object passed as a value is Haxe's
		`$bind`, which lateBind makes late-bound.

		The walk is interpreted and grows with the program, so its finds are kept between builds
		(usesCache, beside the output). A file's finds depend on its own text and on the classes
		its code refers to statically. Whether `Other.cb` counts depends on whether Other declares
		it as a function. Each file's entry therefore records the stamps of the file and of the
		files of those classes. A file is walked again when any of them changed, or when the
		reload's changed-files list names any of them. A file added to the program can change
		how names elsewhere resolve, so it makes every file walk again.
	**/
	static function findStaticValues(types:Array<ModuleType>) {
		var started = Sys.time();
		staticValues = [];
		var cache:Map<String, FileUses> = [];
		if (usesCache != null && FileSystem.exists(usesCache)) {
			try {
				var data:haxe.DynamicAccess<FileUses> = haxe.Json.parse(sys.io.File.getContent(usesCache));
				for (file => entry in data)
					cache.set(file, entry);
			} catch (_) {}
		}
		var changed = changedFiles();
		// The classes of each file, in the order the types come.
		var byFile = new Map<String, Array<ClassType>>();
		var files = [];
		for (t in types)
			switch (t) {
				case TClassDecl(_.get() => c) if (!c.isExtern && !isLibraryOwn(c)):
					var file = fileOf(c.pos);
					if (file == null)
						continue;
					var list = byFile.get(file);
					if (list == null) {
						byFile.set(file, list = []);
						files.push(file);
					}
					list.push(c);
				default:
			}
		var stamps = new Map<String, Stamp>();
		function stamp(file:String):Stamp {
			var s = stamps.get(file);
			if (s == null) {
				var stat = try FileSystem.stat(file) catch (_) null;
				stamps.set(file, s = {file: file, mtime: stat == null ? -1. : stat.mtime.getTime(), size: stat == null ? -1 : stat.size});
			}
			return s;
		}
		function unchanged(s:Stamp):Bool {
			var now = stamp(s.file);
			return now.size >= 0 && !changed.exists(s.file) && now.mtime == s.mtime && now.size == s.size;
		}
		var added = files.exists(f -> !cache.exists(f));
		var fresh = new haxe.DynamicAccess<FileUses>();
		var dirty = false;
		var walked = 0;
		for (file in files) {
			var own = stamp(file);
			var cached = added ? null : cache.get(file);
			var entry:FileUses;
			if (cached != null && cached.deps != null && unchanged({file: file, mtime: cached.mtime, size: cached.size})
				&& cached.deps.foreach(unchanged)) {
				entry = cached;
			} else {
				currentUses = [];
				currentDeps = [];
				for (c in byFile.get(file)) {
					var fields = c.statics.get().concat(c.fields.get());
					if (c.constructor != null)
						fields.push(c.constructor.get());
					for (f in fields) {
						var e = f.expr();
						if (e != null)
							valuesIn(e, false);
					}
				}
				currentDeps.remove(file);
				entry = {mtime: own.mtime, size: own.size, uses: currentUses, deps: [for (d in currentDeps.keys()) stamp(d)]};
				currentUses = null;
				currentDeps = null;
				walked++;
				dirty = true;
			}
			fresh.set(file, entry);
			for (u in entry.uses) {
				var found = staticValues.get(u.target);
				if (found == null)
					staticValues.set(u.target, found = {cls: u.cls, names: []});
				if (!found.names.exists(u.name))
					found.names.set(u.name, Context.makePosition({file: u.file, min: u.min, max: u.max}));
			}
		}
		if (!dirty)
			for (file in cache.keys())
				if (!fresh.exists(file))
					dirty = true;
		if (dirty && usesCache != null)
			try {
				// (The output's directory may not exist yet on the first build.)
				if (!FileSystem.exists(Path.directory(usesCache)))
					FileSystem.createDirectory(Path.directory(usesCache));
				sys.io.File.saveContent(usesCache, haxe.Json.stringify(fresh));
			} catch (_) {}
		if (Context.defined("hotreload_times"))
			Sys.println('hotreload: static values: ${files.length} files, $walked walked, ${Std.int((Sys.time() - started) * 1000)} ms');
	}

	static function valuesIn(e:TypedExpr, called:Bool) {
		switch (e.expr) {
			case TField(_, FStatic(_.get() => c, _)) if (!isLibraryOwn(c)):
				currentDeps.set(fileOf(c.pos), true);
			default:
		}
		switch (e.expr) {
			case TCall(callee, args):
				valuesIn(callee, true);
				for (a in args)
					valuesIn(a, false);
			case TParenthesis(x) | TMeta(_, x):
				valuesIn(x, called);
			case TField(sub, FStatic(_.get() => c, _.get() => cf)) if (!called && cf.kind.match(FMethod(MethNormal)) && !c.isExtern && !isLibraryOwn(c)):
				var p = Context.getPosInfos(e.pos);
				currentUses.push({target: jsName(c), cls: fullName(c.pack, c.name), name: cf.name, file: p.file, min: p.min, max: p.max});
				valuesIn(sub, false);
			default:
				e.iter(x -> valuesIn(x, false));
		}
	}

	/** Returns whether a class belongs to the standard library or to this one, which are never reloaded. **/
	static function isLibraryOwn(c:ClassType):Bool {
		var file = fileOf(c.pos);
		return file == null || file.startsWith(stdDir()) || file.startsWith(ownDir());
	}

	/**
		Returns a class's name in the JS output, as Haxe's genjs writes it.

		The name is the class's flat path. An abstract's implementation takes the abstract's.
	**/
	static function jsName(c:ClassType):String {
		var native = c.meta.extract(":native");
		if (native.length > 0 && native[0].params.length > 0)
			switch (native[0].params[0].expr) {
				case EConst(CString(s)):
					return flatPath(s.split("."));
				default:
			}
		var path = switch (c.kind) {
			case KAbstractImpl(_.get() => a): a.pack.concat([a.name]);
			default: c.pack.concat([c.name]);
		}
		return flatPath(path);
	}

	static function flatPath(path:Array<String>):String
		return [for (part in path) part.split("_").join("_$")].join("_");

	/** The loop guard's function, beside the output's `"use strict"` (`guardLoops`). **/
	static inline var LOOP_GUARD = " let $hot_n = 0; const $hot_loop = () => { if( (++$hot_n & 63) == 0 ) { const h = globalThis.__hotreload; if( h && h.loop ) h.loop(); } };";

	/**
		Makes the output's loops stop when one that a reload brought in never ends.

		Each `while` and `do` loop, which is every loop Haxe writes, calls `$hot_loop` in its
		condition (`while($hot_loop(),x < 3)`), and JsSwap.loopCheck throws once the code has run
		too long. Haxe writes `while(` first on its line, or after a `do` block's `}`, so the text
		of a string is not taken for one. No line moves for the source map. `-D
		hotreload_loop_limit=0` leaves the loops as they are.
	**/
	static function guardLoops(text:String):String {
		var strict = text.indexOf('"use strict";');
		var limit = Context.definedValue("hotreload_loop_limit");
		if (strict < 0 || text.indexOf("$hot_loop") >= 0 || (limit != null && !(Std.parseFloat(limit) > 0)))
			return text;
		var started = Sys.time();
		// (Split and joined: the macro interpreter takes long to go through the text itself.)
		var parts = text.substr(strict + 13).split("while(");
		for (i in 1...parts.length) {
			var before = parts[i - 1];
			var at = before.length;
			if (before.endsWith("} "))
				at -= 2;
			while (at > 0 && before.fastCodeAt(at - 1) == "\t".code)
				at--;
			if (at > 0 && before.fastCodeAt(at - 1) == "\n".code)
				parts[i] = "$hot_loop()," + parts[i];
		}
		var guarded = text.substr(0, strict + 13) + LOOP_GUARD + parts.join("while(");
		if (Context.defined("hotreload_times"))
			Sys.println('hotreload: loop guard: ${parts.length - 1} loops, ${Std.int((Sys.time() - started) * 1000)} ms');
		return guarded;
	}

	/**
		Returns whether a static's first value is worked out from constants only: literals,
		operators, and other statics of which the same is true.

		Each build then gives the same one unless a constant was edited, which a reload can tell
		by the value (JsSwap.noteFirstValues). One that calls a function or reads the page's state
		may differ each time it loads, and is compared by its text alone.
	**/
	static function isFixed(e:TypedExpr, depth = 0):Bool {
		if (e == null || depth > 8)
			return false;
		return switch (e.expr) {
			case TConst(TThis | TSuper): false;
			case TConst(_): true;
			case TParenthesis(x) | TMeta(_, x) | TCast(x, _): isFixed(x, depth);
			case TUnop(OpNeg | OpNot | OpNegBits, _, x): isFixed(x, depth);
			case TBinop(OpAssign | OpAssignOp(_), _, _): false;
			case TBinop(_, a, b): isFixed(a, depth) && isFixed(b, depth);
			case TIf(a, b, c): isFixed(a, depth) && isFixed(b, depth) && isFixed(c, depth);
			case TField(_, FStatic(_.get() => c, _.get() => f)):
				!c.isExtern && f.kind.match(FVar(AccNormal | AccNo | AccInline | AccCtor, _)) && isFixed(f.expr(), depth + 1);
			default: false;
		}
	}

	/**
		Returns the value of an instance field's initializer that reads constants (`MAX_HP`,
		`MAX_HP / 2`), as JSON, or null when it does anything else.

		Inline and final statics are constants here. Another static can change as the program runs.
	**/
	static function constantOf(e:TypedExpr, depth = 0):Null<String> {
		function value(e:TypedExpr, depth:Int):Dynamic {
			if (e == null || depth > 8)
				return null;
			return switch (e.expr) {
				case TConst(TInt(i)): i;
				case TConst(TFloat(s)): Std.parseFloat(s);
				case TConst(TString(s)): s;
				case TConst(TBool(b)): b;
				case TParenthesis(x) | TMeta(_, x) | TCast(x, null): value(x, depth);
				case TUnop(OpNeg, _, x):
					var v:Dynamic = value(x, depth);
					v is Float ? -(v : Float) : null;
				case TBinop(op, a, b):
					var x:Dynamic = value(a, depth), y:Dynamic = value(b, depth);
					if (!(x is Float) || !(y is Float))
						return null;
					var p:Float = x, q:Float = y;
					switch (op) {
						case OpAdd: p + q;
						case OpSub: p - q;
						case OpMult: p * q;
						case OpDiv: p / q;
						default: null;
					}
				case TField(_, FStatic(_.get() => c, _.get() => f)) if (!c.isExtern && (f.isFinal || f.kind.match(FVar(AccInline, _)))):
					value(f.expr(), depth + 1);
				default: null;
			}
		}
		var v:Dynamic = value(e, depth);
		if (v == null || (v is Float && (Math.isNaN(v) || !Math.isFinite(v))))
			return null;
		return haxe.Json.stringify(v);
	}

	/**
		Builds the main class of a hot build (`@:build`), the one class the macro builds.

		Its `main` returns at once in a reloaded bundle. The guard keeps the body's position,
		so the body as written is what a reload compares (`CodeInfo`).

		Every other class is read after typing (`collect`). A build macro on each class would
		run before its imports are resolved, which Haxe 4 does in a way that breaks classes
		that import each other's statics (`import A.*` in B and `import B.*` in A).
	**/
	public static function buildMain():Array<Field> {
		var fields = Context.getBuildFields();
		for (field in fields)
			if (field.name == "main" && field.access.contains(AStatic))
				switch (field.kind) {
					case FFun(f) if (f.expr != null):
						// A reloaded bundle's classes replace the running ones. Its main must not
						// start the program a second time.
						f.expr = {expr: EBlock([macro if (hotreload.Reloader.isReload()) return, f.expr]), pos: f.expr.pos};
						return fields;
					default:
				}
		return null;
	}

	/** The name of the class that holds the field initializers (`collect`). **/
	static inline var INITS = "FieldInits";

	/** What `attach` adds to each class in the output, by the class's JS name. **/
	static var attachments:Map<String, Array<String>>;

	/**
		The `dynamic` static functions of each class, the standard library's too, by the class's
		JS name (`collect`). The output keeps each one's first function (`__hot_dynamic__`), so a
		reload tells whether the program replaced it (JsSwap).
	**/
	static var dynamics:Map<String, Array<String>>;

	/** The file the classes' records are kept in between builds, beside the output. **/
	static var recordsCache:String;

	/** The records of the build before, when the macro context was kept (`collect`). **/
	static var kept:{key:String, path:String, files:Map<String, FileRecords>};

	/** The version of the records' format, which a cache from another one is not read with. **/
	static inline var RECORDS_FORMAT = 7;

	/**
		Reads every class of the program, after typing, for the reload's data.

		For each class that is not the standard library's, it records the statics' types and
		first values (`__hot_statics__`), the code a reload compares (`__hot_code__`), the
		reload hooks (`__hot_hooks__`), and an abstract's registration under its name. `attach`
		adds them to the output. The instance fields' initializers, already typed, become
		functions of a generated class (`hotreload.FieldInits`), from which a carried-over
		object's new fields start.

		A class's record depends only on its file's text, the defines and the main class. The
		records are kept between builds (recordsCache, beside the output), by each file's size
		and modification time, so a file is read again only when it changed, or when a constant
		that one of its fields starts from did (`sameConstants`). The initializers
		are typed code, taken every build, so a class has them in every bundle, also one built
		after a bundle that added a field failed to load.
	**/
	static function collect(types:Array<ModuleType>) {
		var started = Sys.time();
		attachments = [];
		dynamics = [];
		sources = [];
		var key = recordsKey();
		// A compilation server that keeps the macro context keeps them from the build before.
		// Each is checked against its file in any case.
		var cache = kept != null && kept.key == key && kept.path == recordsCache ? kept.files : readRecords(recordsCache, key);
		var changed = changedFiles();
		var fresh = new Map<String, FileRecords>();
		var stamps = new Map<String, Stamp>();
		var dirty = false;
		var read = 0;
		var inits:Array<Field> = [];
		for (t in types)
			switch (t) {
				case TClassDecl(_.get() => c) if (!c.isInterface && !c.isExtern):
					var replaceable = [for (f in c.statics.get()) if (f.kind.match(FMethod(MethDynamic))) f.name];
					if (replaceable.length > 0)
						dynamics.set(jsName(c), replaceable);
					var file = fileOf(c.pos);
					if (file == null || file.startsWith(stdDir()))
						continue;
					var entry = fresh.get(file);
					if (entry == null) {
						var stamp = stamps.get(file);
						if (stamp == null) {
							var stat = try FileSystem.stat(file) catch (_) null;
							stamps.set(file, stamp = {file: file, mtime: stat == null ? -1. : stat.mtime.getTime(), size: stat == null ? -1 : stat.size});
						}
						var cached = cache.get(file);
						entry = cached != null && stamp.size >= 0 && !changed.exists(file) && cached.mtime == stamp.mtime && cached.size == stamp.size
							? cached : {mtime: stamp.mtime, size: stamp.size, classes: new Map()};
						fresh.set(file, entry);
					}
					var name = fullName(c.pack, c.name);
					var record = entry.classes.get(name);
					if (record == null || !sameConstants(c, record)) {
						record = readClass(c, file);
						read++;
						entry.classes.set(name, record);
						dirty = true;
					}
					useRecord(c, record, inits);
				default:
			}
		if (!dirty)
			for (file in cache.keys())
				if (!fresh.exists(file))
					dirty = true;
		if (dirty && recordsCache != null)
			writeRecords(recordsCache, key, fresh);
		kept = {key: key, path: recordsCache, files: fresh};
		if (Context.defined("hotreload_times"))
			Sys.println('hotreload: reload data: ${Lambda.count(fresh)} files, $read classes read, ${Std.int((Sys.time() - started) * 1000)} ms');
		sources = null;
		if (inits.length > 0)
			Context.defineType({
				pack: ["hotreload"],
				name: INITS,
				pos: Context.currentPos(),
				meta: [{name: ":keep", pos: Context.currentPos()}, {name: ":noCompletion", pos: Context.currentPos()}],
				kind: TDClass(),
				fields: inits,
			});
	}

	/**
		Returns whether the fields of a class whose first values are worked out from constants
		still give what its kept record found. Another file's constant can have been edited.
	**/
	static function sameConstants(c:ClassType, record:ClassRecord):Bool {
		if (record.constants.length == 0)
			return true;
		var statics = c.statics.get(), fields = c.fields.get();
		return record.constants.foreach(k -> {
			var f = (k.isStatic ? statics : fields).find(f -> f.name == k.field);
			f != null && constantFound(f, k.isStatic) == k.found;
		});
	}

	/**
		Returns what a record has of a field's first value that isn't a literal: of a static,
		whether it is worked out from constants only (`isFixed`), and of an instance's field, its
		value if it is (`constantOf`). "" when it isn't.
	**/
	static function constantFound(f:ClassField, isStatic:Bool):String {
		if (isStatic)
			return isFixed(f.expr()) ? "fixed" : "";
		var value = constantOf(f.expr());
		return value == null ? "" : value;
	}

	/**
		Reads the records kept between builds (`collect`).

		They are kept as lines, which the macro interpreter reads and writes several times
		faster than JSON: `F` a file (its path, modification time and size), `C` one of its
		classes (its name, JS name and fields whose initializers are taken), `H` where the
		class has `@:hot`, `V` what was found of a field that starts from constants, and `L` a
		line `attach` adds to it.

		@return  The records, or none when there are none for this key.
	**/
	static function readRecords(path:String, key:String):Map<String, FileRecords> {
		var files = new Map<String, FileRecords>();
		var text = path == null ? null : try sys.io.File.getContent(path) catch (_) null;
		if (text == null)
			return files;
		var lines = text.split("\n");
		if (lines[0] != 'hotreload-classes $key')
			return files;
		var file:FileRecords = null;
		var record:ClassRecord = null;
		for (i in 1...lines.length) {
			var line = lines[i];
			switch (line.charAt(0)) {
				case "F":
					var parts = line.split("\t");
					file = {mtime: Std.parseFloat(parts[2]), size: Std.parseInt(parts[3]), classes: new Map()};
					files.set(parts[1], file);
				case "C" if (file != null):
					var parts = line.split("\t");
					record = {js: parts[2], lines: [], inits: parts[3] == "" ? [] : parts[3].split(","), hot: [], constants: []};
					file.classes.set(parts[1], record);
				case "H" if (record != null):
					var parts = line.split("\t");
					record.hot.push({min: Std.parseInt(parts[1]), max: Std.parseInt(parts[2]), file: parts.slice(3).join("\t")});
				case "V" if (record != null):
					var parts = line.split("\t");
					record.constants.push({isStatic: parts[1] == "s", field: parts[2], found: parts.slice(3).join("\t")});
				case "L" if (record != null):
					record.lines.push(line.substr(2));
				default:
			}
		}
		return files;
	}

	/** Writes the records to keep between builds (`readRecords`). **/
	static function writeRecords(path:String, key:String, files:Map<String, FileRecords>) {
		var out = new StringBuf();
		out.add('hotreload-classes $key\n');
		for (name => file in files) {
			out.add('F\t$name\t${file.mtime}\t${file.size}\n');
			for (cls => record in file.classes) {
				out.add('C\t$cls\t${record.js}\t${record.inits.join(",")}\n');
				for (h in record.hot)
					out.add('H\t${h.min}\t${h.max}\t${h.file}\n');
				for (k in record.constants)
					out.add('V\t${k.isStatic ? "s" : "i"}\t${k.field}\t${k.found}\n');
				for (line in record.lines)
					out.add('L\t$line\n');
			}
		}
		try {
			if (!FileSystem.exists(Path.directory(path)))
				FileSystem.createDirectory(Path.directory(path));
			sys.io.File.saveContent(path, out.toString());
		} catch (_) {}
	}

	/**
		Returns what the records depend on besides the files: the format, the main class and the
		defines (a file's code depends on its `#if`s). The dev server's own defines are left out.
	**/
	static function recordsKey():String {
		var defines = [for (k => v in Context.getDefines()) if (!k.startsWith("hotreload")) '$k=$v'];
		defines.sort(Reflect.compare);
		return haxe.crypto.Md5.encode('$RECORDS_FORMAT\n$mainClass\n${defines.join("\n")}');
	}

	/** Adds a class's record to the output's attachments, and its field initializers to `inits`. **/
	static function useRecord(c:ClassType, record:ClassRecord, inits:Array<Field>) {
		if (mode == Js)
			for (p in record.hot)
				Context.warning("hotreload: @:hot is deprecated: every static is kept now. "
					+ "Remove it, or use @:resetOnHotReload to reset a static on every reload.", Context.makePosition(p));
		var add = record.lines.copy();
		if (record.inits.length > 0) {
			var sets = [];
			var fields = c.fields.get();
			for (name in record.inits) {
				var field = fields.find(f -> f.name == name);
				var typed = field == null ? null : field.expr();
				if (typed != null) {
					var value = Context.storeTypedExpr(typed);
					sets.push(macro if (!std.Reflect.hasField(o, $v{name})) std.Reflect.setField(o, $v{name}, $value));
				}
			}
			if (sets.length > 0) {
				var fn = "i" + inits.length;
				inits.push({
					name: fn,
					access: [APublic, AStatic],
					kind: FFun({args: [{name: "o", type: macro:Dynamic}], ret: macro:Void, expr: macro $b{sets}}),
					pos: c.pos,
				});
				// Not enumerable, as a method is, so it is not taken for one of the object's fields.
				var initName = "__hot_init_" + fullName(c.pack, c.name).replace(".", "_");
				add.push('Object.defineProperty(${record.js}.prototype, ${haxe.Json.stringify(initName)}, {value: function() { ${flatPath(["hotreload", INITS])}.$fn(this); }, writable: true, configurable: true});');
			}
		}
		if (add.length > 0)
			attachments.set(record.js, add);
	}

	/** Reads one class's record (`collect`), from its fields' declarations. **/
	static function readClass(c:ClassType, file:String):ClassRecord {
		var className = fullName(c.pack, c.name);
		var js = jsName(c);
		var abstractImpl = c.kind.match(KAbstractImpl(_));
		var own = file.startsWith(ownDir());
		var main = mainClass != null && className == mainClass;
		var statics:Array<String> = [];
		var hooks:Array<String> = [];
		var hot:Array<{file:String, min:Int, max:Int}> = [];
		var initNames:Array<String> = [];
		var code = new CodeInfo();
		var constants = [];
		var fields = [for (f in c.statics.get()) {field: f, isStatic: true}].concat([for (f in c.fields.get()) {field: f, isStatic: false}]);
		if (c.constructor != null)
			fields.push({field: c.constructor.get(), isStatic: false});
		// In the order they are written, so the records and their messages are too.
		fields.sort((a, b) -> Context.getPosInfos(a.field.pos).min - Context.getPosInfos(b.field.pos).min);
		for (entry in fields) {
			var f = entry.field;
			var hook = f.meta.extract(":beforeHotReload").concat(f.meta.extract(":afterHotReload"))[0];
			var reset = f.meta.has(":resetOnHotReload");
			if (hook != null || reset)
				checkMeta(f, entry.isStatic, hook, reset);
			for (m in f.meta.extract(":hot"))
				hot.push(Context.getPosInfos(m.pos));
			switch (f.kind) {
				case FMethod(MethMacro):
				case FMethod(_):
					var d = declaration(f, true);
					if (d != null && d.code != null)
						code.method(f.name, d.code, entry.isStatic, entry.isStatic && main);
					if (hook != null)
						hooks.push('[${hook.name == ":afterHotReload"}, ${haxe.Json.stringify(className + "." + f.name)}, ${haxe.Json.stringify(f.name)}]');
				case FVar(read, _) if (hasStorage(f)):
					var d = declaration(f, false);
					var init = d == null ? null : d.code;
					var type = d == null ? null : d.type;
					if (entry.isStatic) {
						// A static's type and first value, as written, which a reload compares
						// (JsSwap). A static whose first value was edited starts over from the new
						// one. A static whose type changed keeps its value when the value is still
						// the same kind.
						var info = [];
						if (type != null)
							info.push('"type":${haxe.Json.stringify(type)}');
						if (init != null) {
							info.push('"init":${haxe.Json.stringify(init.valueHash())}');
							info.push('"text":${haxe.Json.stringify(init.shortText())}');
						}
						if (reset)
							info.push('"reset":true');
						else if (init != null && init.literal() == null) {
							var found = constantFound(f, true);
							constants.push({field: f.name, isStatic: true, found: found});
							if (found != "")
								info.push('"fixed":true');
						}
						if (info.length > 0)
							statics.push('${haxe.Json.stringify(f.name)}:{${info.join(",")}}');
					} else {
						var found = "";
						if (init != null && init.literal() == null) {
							found = constantFound(f, false);
							constants.push({field: f.name, isStatic: false, found: found});
						}
						code.field(f.name, init, type == null ? "" : type, f.type, found == "" ? null : found);
						if (init != null && (read == AccNormal || read == AccNo) && !abstractImpl)
							initNames.push(f.name);
					}
				default:
			}
		}
		var lines = [];
		if (statics.length > 0)
			lines.push('$js.__hot_statics__ = {${statics.join(",")}};');
		if (hooks.length > 0)
			lines.push('$js.__hot_hooks__ = [${hooks.join(",")}];');
		// Haxe leaves an abstract's implementation out of $hxClasses, where a swap finds a
		// bundle's classes. It is added under the abstract's name, so its statics are kept.
		if (abstractImpl && !own) {
			var a = switch (c.kind) {
				case KAbstractImpl(a): a.get();
				default: null;
			}
			lines.push("$hxClasses[" + haxe.Json.stringify(fullName(a.pack, a.name)) + "] = " + js + ";");
		}
		if (!abstractImpl && !own) {
			var info = code.json();
			if (info != null)
				lines.push('$js.__hot_code__ = $info;');
		}
		// (Without any, nothing another file's edit changes is in the record.)
		if (constants.foreach(k -> k.found == ""))
			constants = [];
		return {js: js, lines: lines, inits: initNames, hot: hot, constants: constants};
	}

	/**
		Adds the reload data (`collect`), the late-bound static functions (`findStaticValues`) and
		the `dynamic` static functions' first functions (`dynamics`) to the output, each on its
		class's closing line, so no line moves for the source map.

		A class the output does not have (removed as dead code) gets nothing. A static function
		passed as a value whose class is not found is reported.
	**/
	static function attach(text:String):String {
		var lines = attachments == null ? new Map<String, Array<String>>() : [for (k => v in attachments) k => v.copy()];
		if (staticValues != null)
			for (name => entry in staticValues) {
				var names = [for (n in entry.names.keys()) n];
				names.sort(Reflect.compare);
				var line = 'for (const k of ${haxe.Json.stringify(names)}) { const f = $name[k], w = function() { return w.__hot_impl__.apply(this,arguments); }; w.__hot_impl__ = f; $name[k] = w; }';
				if (!lines.exists(name))
					lines.set(name, []);
				lines.get(name).push(line);
			}
		// After the late-bound wrappers, so a wrapped one is its first function too.
		if (dynamics != null)
			for (name => names in dynamics) {
				if (!lines.exists(name))
					lines.set(name, []);
				lines.get(name).push('$name.__hot_dynamic__ = {${[for (n in names) '${haxe.Json.stringify(n)}: $name[${haxe.Json.stringify(n)}]'].join(", ")}};');
			}
		if (!lines.keys().hasNext())
			return text;
		// Each class's closing line, found in one pass: `class Name ` at a line's start, then
		// the next `}` at a line's start.
		var inserts:Array<{at:Int, line:String}> = [];
		var found = new Map<String, Bool>();
		var i = text.indexOf("\nclass ");
		while (i >= 0) {
			var nameStart = i + 7;
			var nameEnd = text.indexOf(" ", nameStart);
			var close = text.indexOf("\n}", nameStart);
			if (nameEnd < 0 || close < 0)
				break;
			var name = text.substring(nameStart, nameEnd);
			var add = lines.get(name);
			if (add != null && !found.exists(name)) {
				found.set(name, true);
				var at = close + 2;
				var line = " " + add.join(" ");
				if (text.substr(at, line.length) != line)
					inserts.push({at: at, line: line});
			}
			i = text.indexOf("\nclass ", close + 2);
		}
		if (staticValues != null)
			for (name => entry in staticValues)
				if (!found.exists(name)) {
					var names = [for (n in entry.names.keys()) n];
					names.sort(Reflect.compare);
					for (n in names)
						Context.warning('hotreload: ${entry.cls}.$n passed as a value keeps its old code after a reload ($name not found in the output); call it from a lambda, x -> $n(x)', entry.names.get(n));
				}
		if (inserts.length == 0)
			return text;
		var out = new StringBuf();
		var from = 0;
		for (ins in inserts) {
			out.addSub(text, from, ins.at - from);
			out.add(ins.line);
			from = ins.at;
		}
		out.addSub(text, from);
		return out.toString();
	}

	/**
		Checks that the reload metadata is on a field it applies to.

		A hook (`@:beforeHotReload`, `@:afterHotReload`) must be a static function with no
		parameters. `@:resetOnHotReload` must be on a static var that holds a value.
	**/
	static function checkMeta(field:ClassField, isStatic:Bool, hook:MetadataEntry, reset:Bool) {
		if (!isStatic)
			Context.error("the reload hooks and @:resetOnHotReload are for statics: an instance is carried across a reload with its fields",
				field.pos);
		if (hook != null) {
			switch (field.kind) {
				case FMethod(_):
				default: Context.error('@${hook.name}: a static function', field.pos);
			}
			switch (field.type.follow()) {
				case TFun(args, _) if (args.length > 0):
					Context.error('@${hook.name}: a function with no parameters', field.pos);
				default:
			}
		}
		if (reset && !hasStorage(field))
			Context.error("@:resetOnHotReload: a static var that holds a value", field.pos);
	}

	/**
		Returns whether a var or property holds a value.

		A var holds one. A property holds one when either side is `default` or `null`, or when
		it has `@:isVar`. A property such as `(get, never)` or `(get, set)` holds none. Its value
		comes from its accessors. An inline var is a constant, with nothing to keep.
	**/
	static function hasStorage(field:ClassField):Bool {
		return switch (field.kind) {
			case FVar(AccInline, _): false;
			case FVar(read, write):
				read == AccNormal || read == AccNo || write == AccNormal || write == AccNo || write == AccCtor || field.meta.has(":isVar");
			default: false;
		}
	}

	/** The source files `declaration` read this build, by the name the compiler gives each. **/
	static var sources:Map<String, Null<SourceFile>>;

	/**
		Returns a field's declaration as written: a method's body, or a var's first value and type.

		The code is read from the field's declaration in the source, so it is the code as the
		file has it, whatever a macro or the compiler made of it since. (The typed code of a
		module a compilation server kept has been processed further: its constructor holds the
		field initializers.) The declaration is parsed as an expression once its modifiers are left
		out (`function name(...) {...}`, `var name:T = e`), and printed again, so an edit to its
		layout or its comments is not taken for one to the code.

		@param f  The field.
		@param method  True for a method, false for a var or property.
		@return  The declaration, or null when the field has none as written (a constructor the
			compiler made, a field a macro made from nothing).
	**/
	static function declaration(f:ClassField, method:Bool):Null<{code:Null<Written>, type:Null<String>}> {
		var p = Context.getPosInfos(f.pos);
		if (p.file == null || p.file == "" || p.max <= p.min)
			return null;
		var file = sources.get(p.file);
		if (file == null && !sources.exists(p.file)) {
			var text = try sys.io.File.getContent(Path.normalize(FileSystem.absolutePath(p.file))) catch (_) null;
			file = text == null ? null : new SourceFile(p.file, text);
			sources.set(p.file, file);
		}
		if (file == null || p.max > file.text.length)
			return null;
		var start = declarationStart(file.text, p.min, p.max, method);
		if (start < 0)
			return null;
		var text = file.text.substring(start, p.max);
		if (method) {
			// A function named `new` is no expression. The name keeps its length, so the
			// positions after it stay.
			if (f.name == "new")
				text = ~/^function\s+new\b/.map(text, m -> m.matched(0).substr(0, m.matched(0).length - 3) + "_nw");
		} else {
			// A property's accessors are no part of an expression (`var x(get, null):T = e`).
			text = ~/^((?:var|final)\s+[A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\)/.replace(text, "$1");
			// Nor is the declaration's closing `;`.
			text = ~/;\s*$/.replace(text, "");
		}
		// Parsed inline, its positions are the code's own (Context.parse gives each part the
		// whole's), counted from the start of the declaration, since it is parsed from 0.
		var parsed = try Context.parseInlineString(text, Context.makePosition({file: p.file, min: 0, max: 0})) catch (_) null;
		return switch (parsed == null ? null : parsed.expr) {
			case EFunction(_, fn) if (method):
				{code: fn.expr == null ? null : new Written(fn.expr, file, start), type: null};
			case EVars([v]) if (!method):
				{code: v.expr == null ? null : new Written(v.expr, file, start), type: v.type == null ? null : v.type.toString()};
			default: null;
		}
	}

	/**
		Returns where a declaration's `function`, `var` or `final` is, past its metadata and modifiers.

		@return  The position, or -1 when the text there is no such declaration.
	**/
	static function declarationStart(source:String, min:Int, max:Int, method:Bool):Int {
		var i = min;
		inline function code(at:Int)
			return at < max ? StringTools.fastCodeAt(source, at) : -1;
		function isWord(c:Int)
			return c == "_".code || (c >= "a".code && c <= "z".code) || (c >= "A".code && c <= "Z".code) || (c >= "0".code && c <= "9".code);
		function skipSpace() {
			while (i < max) {
				var c = code(i);
				if (c == " ".code || c == "\t".code || c == "\n".code || c == "\r".code)
					i++;
				else if (c == "/".code && code(i + 1) == "/".code)
					while (i < max && code(i) != "\n".code)
						i++;
				else if (c == "/".code && code(i + 1) == "*".code) {
					i += 2;
					while (i < max && !(code(i) == "*".code && code(i + 1) == "/".code))
						i++;
					i += 2;
				} else
					break;
			}
		}
		while (i < max) {
			skipSpace();
			var c = code(i);
			if (c == "@".code) {
				// Metadata, with its arguments.
				i++;
				while (i < max && (isWord(code(i)) || code(i) == ":".code || code(i) == ".".code))
					i++;
				if (code(i) == "(".code) {
					var depth = 0;
					var quote = -1;
					while (i < max) {
						var d = code(i);
						if (quote >= 0) {
							if (d == "\\".code)
								i++;
							else if (d == quote)
								quote = -1;
						} else if (d == "\"".code || d == "'".code)
							quote = d;
						else if (d == "(".code)
							depth++;
						else if (d == ")".code && --depth == 0) {
							i++;
							break;
						}
						i++;
					}
				}
				continue;
			}
			var wordStart = i;
			while (i < max && isWord(code(i)))
				i++;
			var word = source.substring(wordStart, i);
			switch (word) {
				case "function" if (method):
					return wordStart;
				case "var" if (!method):
					return wordStart;
				case "final":
					// A final var, or a modifier before `function` or `var`.
					var save = i;
					skipSpace();
					var next = i;
					while (i < max && isWord(code(i)))
						i++;
					var after = source.substring(next, i);
					i = save;
					if (after != "function" && after != "var")
						return method ? -1 : wordStart;
				case "public" | "private" | "static" | "override" | "inline" | "dynamic" | "extern" | "overload" | "macro" | "abstract":
				default:
					return -1;
			}
		}
		return -1;
	}

	static var std:String;

	/** Returns the standard library's directory, which is never the project's. **/
	static function stdDir():String {
		if (std == null)
			// StdTypes.hx is only at the standard library's root. (Std.hx is overridden per target,
			// in cpp/_std/ and js/_std/.)
			std = Path.addTrailingSlash(Path.directory(Path.normalize(FileSystem.absolutePath(Context.resolvePath("StdTypes.hx")))));
		return std;
	}

	static var own:String;

	/**
		Returns this library's own class path (its src/), which is never the project's.

		Wherever the library is, the reloader's statics are not started over, and its code is
		not warned about.
	**/
	static function ownDir():String {
		if (own == null)
			own = Path.addTrailingSlash(Path.directory(Path.directory(Path.normalize(FileSystem.absolutePath(Context.resolvePath("hotreload/Builder.hx"))))));
		return own;
	}

	static function fullName(pack:Array<String>, name:String):String {
		return pack.length == 0 ? name : pack.join(".") + "." + name;
	}

	static function fileOf(pos:Position):String {
		var file = Context.getPosInfos(pos).file;
		if (file == null || file == "" || file.startsWith("?"))
			return null;
		if (fileNames == null)
			fileNames = [];
		var path = fileNames.get(file);
		if (path == null)
			fileNames.set(file, path = Path.normalize(FileSystem.absolutePath(file)));
		return path;
	}

	/** Each file's absolute path, by the name the compiler gives it, this build (`fileOf`). **/
	static var fileNames:Map<String, String>;

	/**
		Returns the files the dev server says changed since its last build (`-D
		hotreload_invalidate`), by their absolute paths.

		A file is taken for changed when it is listed, as well as when its size or modification
		time changed: two edits within a second can leave both as they were.
	**/
	static function changedFiles():Map<String, Bool> {
		var changed = new Map<String, Bool>();
		if (Context.defined("hotreload_invalidate")) {
			var list = try sys.io.File.getContent(Context.definedValue("hotreload_invalidate")) catch (_) "";
			for (f in list.split("\n"))
				if (f != "")
					changed.set(Path.normalize(FileSystem.absolutePath(f)), true);
		}
		return changed;
	}

	static function absolute(cwd:String, path:String):String {
		return Path.isAbsolute(path) ? path : Path.join([cwd, path]);
	}
	#end
}

#if macro
/** Represents a source file that `Builder.declaration` read. **/
private class SourceFile {
	/** The file's name, as the compiler gives it. **/
	public var name(default, null):String;

	public var text(default, null):String;

	var lineStarts:Array<Int>;

	public function new(name:String, text:String) {
		this.name = name;
		this.text = text;
	}

	/** Returns the line (from 1) of a position in the file. **/
	public function lineOf(at:Int):Int {
		if (lineStarts == null) {
			lineStarts = [0];
			for (i in 0...text.length)
				if (StringTools.fastCodeAt(text, i) == "\n".code)
					lineStarts.push(i + 1);
		}
		var lo = 0, hi = lineStarts.length - 1;
		while (lo < hi) {
			var mid = (lo + hi + 1) >> 1;
			if (lineStarts[mid] <= at)
				lo = mid;
			else
				hi = mid - 1;
		}
		return lo + 1;
	}
}

/**
	Represents a field's code as written (`Builder.declaration`): a method's body, or a var's
	first value. What a reload compares is worked out from it when first asked for.
**/
private class Written {
	var expr:Expr;
	var file:SourceFile;
	var offset:Int;
	var hash:String;
	var closureList:Array<String>;
	var printed:String;

	public function new(expr:Expr, file:SourceFile, offset:Int) {
		this.expr = expr;
		this.file = file;
		this.offset = offset;
	}

	/** Returns the code's hash, with the closures inside it left out. **/
	public function codeHash():String {
		if (hash == null)
			hash = exprHash(expr);
		return hash;
	}

	/** Returns the hash of a first value, closures included. **/
	public function valueHash():String
		return haxe.crypto.Md5.encode(text());

	/**
		Returns a first value that is a literal (a number, a string or a boolean), as JSON.

		A reload moves the objects still at an edited literal to the new one (`JsSwap`).

		@return  The JSON, or null for any other first value.
	**/
	public function literal():Null<String> {
		function number(text:String, negative:Bool):Null<String> {
			var v = text.startsWith("0x") || text.startsWith("0X") ? Std.parseInt(text) * 1.0 : Std.parseFloat(text);
			return Math.isNaN(v) || !Math.isFinite(v) || text.indexOf("_") >= 0 ? null : haxe.Json.stringify(negative ? -v : v);
		}
		return switch (expr.expr) {
			case EConst(CInt(v, _)) | EConst(CFloat(v, _)): number(v, false);
			case EUnop(OpNeg, false, {expr: EConst(CInt(v, _) | CFloat(v, _))}): number(v, true);
			// (A single-quoted string with a `$` is interpolated, not a literal.)
			case EConst(CString(v, kind)) if (kind != SingleQuotes || v.indexOf("$") < 0): haxe.Json.stringify(v);
			case EConst(CIdent("true")): "true";
			case EConst(CIdent("false")): "false";
			default: null;
		}
	}

	/**
		Returns a first value that names an enum's constructor with no arguments (`Happy`,
		`Mood.Happy`), or an enum abstract's value (`Keep`), for a field of that type.

		A reload moves the objects still at an edited one to the new one (`JsSwap`). A plain
		enum's constructor is recorded by name, since each such constant stays the same object
		across reloads. An enum abstract's is recorded by its value, which is what the field
		holds at run time.

		@param type  The field's type.
		@return  The enum's name and the constructor's (a plain enum), or the value as JSON (an
			enum abstract), each with the name as written. Null for any other first value.
	**/
	public function enumLiteral(type:Type):Null<{?enumName:String, ?ctor:String, ?json:String, text:String}> {
		var name = switch (expr.expr) {
			case EConst(CIdent(n)): n;
			case EField(_, n): n;
			default: return null;
		}
		// (Null<Mood> is a Mood that may be null.)
		var t = type.follow();
		switch (t) {
			case TAbstract(_.get() => {pack: [], name: "Null"}, [inner]): t = inner.follow();
			default:
		}
		switch (t) {
			case TEnum(_.get() => e, _):
				var c = e.constructs.get(name);
				if (c == null)
					return null;
				return switch (c.type.follow()) {
					case TFun(_, _): null; // A constructor with arguments: a new object each time.
					default: {enumName: (e.pack.length > 0 ? e.pack.join(".") + "." : "") + e.name, ctor: name, text: name};
				}
			case TAbstract(_.get() => a, _) if (a.meta.has(":enum") && a.impl != null):
				var f = a.impl.get().statics.get().find(s -> s.name == name);
				var value = f == null ? null : f.expr();
				while (value != null)
					switch (value.expr) {
						case TCast(e, null) | TParenthesis(e) | TMeta(_, e): value = e;
						default: break;
					}
				var json = value == null ? null : switch (value.expr) {
					case TConst(TInt(i)): Std.string(i);
					case TConst(TFloat(v)): Math.isNaN(Std.parseFloat(v)) ? null : haxe.Json.stringify(Std.parseFloat(v));
					case TConst(TString(v)): haxe.Json.stringify(v);
					case TConst(TBool(b)): b ? "true" : "false";
					default: null;
				}
				return json == null ? null : {json: json, text: name};
			default:
				return null;
		}
	}

	/** Returns a first value, shortened for a message (`3.0`, `"seven"`, `new Map()`). **/
	public function shortText():String {
		var t = ~/\s+/g.replace(text(), " ");
		return t.length > 40 ? t.substr(0, 37) + "..." : t;
	}

	/**
		Returns the `while` and `do` loops in the code, outside any closure and any other such
		loop, each with its hash and its line, and the hash of the code around them.

		A loop in `main` may be the program's own frame loop, which keeps running the body it
		started with. A reload says so when only such a loop changed (`JsSwap.compareCode`).
		A `for` loop there is most likely setup that has run, so it is not counted.

		@return  The loops as JSON, and the hash of the code with each loop left out. Null
			when the code has no such loop.
	**/
	public function loops():Null<{loops:Array<String>, outside:String}> {
		var found = [];
		function strip(x:Expr):Expr
			return switch (x.expr) {
				case EWhile(_, _, _):
					var line = file.lineOf(offset + haxe.macro.Context.getPosInfos(x.pos).min);
					found.push('{"hash":${haxe.Json.stringify(exprHash(x))},"at":${haxe.Json.stringify(file.name + ":" + line)}}');
					macro __loop__;
				case EFunction(_, _): x;
				default: x.map(strip);
			}
		var outside = strip(expr);
		return found.length == 0 ? null : {loops: found, outside: exprHash(outside)};
	}

	/** Returns each closure in the code, with its hash and its line, as JSON. **/
	public function closures():Array<String> {
		if (closureList == null) {
			closureList = [];
			closuresIn(expr);
		}
		return closureList;
	}

	function text():String {
		if (printed == null)
			printed = expr.toString();
		return printed;
	}

	function closuresIn(e:Expr) {
		switch (e.expr) {
			case EFunction(kind, f) if (f.expr != null):
				var whole = {expr: EFunction(kind, {args: f.args, ret: f.ret, params: f.params, expr: f.expr}), pos: e.pos};
				var line = file.lineOf(offset + haxe.macro.Context.getPosInfos(e.pos).min);
				closureList.push('{"hash":${haxe.Json.stringify(exprHash(whole, true))},"at":${haxe.Json.stringify(file.name + ":" + line)}}');
				closuresIn(f.expr);
			default:
				e.iter(closuresIn);
		}
	}

	/**
		Returns an expression's hash, with the closures inside it left out.

		@param e  The expression.
		@param self  Optional. True when `e` is the closure being hashed, whose own body is kept.
	**/
	static function exprHash(e:Expr, self = false):String {
		function strip(x:Expr):Expr
			return switch (x.expr) {
				case EFunction(_, _): macro __closure__;
				default: x.map(strip);
			}
		var stripped = switch (e.expr) {
			case EFunction(kind, f) if (self): {expr: EFunction(kind, {args: f.args, ret: f.ret, params: f.params, expr: strip(f.expr)}), pos: e.pos};
			default: strip(e);
		}
		return haxe.crypto.Md5.encode(stripped.toString());
	}
}

/**
	Represents a class's code as written, for a reload to compare (`JsSwap.compareCode`).

	Holds hashes of the main function, the constructor, each instance field's initializer and
	each method's closures, each instance field's type, and an initializer's value when it is
	a literal or an enum's constant. The hash of a closure, a main or a
	constructor leaves out the closures inside it. An edit is therefore reported once, at the
	closure where it was made.
**/
private class CodeInfo {
	var main:String;
	var mainLoops:{loops:Array<String>, outside:String};
	var ctor:String;
	var fields:Array<String> = [];
	var closures:Array<String> = [];

	public function new() {}

	/**
		Records a method's code.

		@param name  The method's name (`new` for the constructor).
		@param body  Its body as written.
		@param isStatic  True for a static function.
		@param mainClass  True when the method's class is the main class.
	**/
	public function method(name:String, body:Written, isStatic:Bool, mainClass:Bool) {
		if (name == "new" && !isStatic)
			ctor = body.codeHash();
		else if (name == "main" && isStatic && mainClass) {
			main = body.codeHash();
			mainLoops = body.loops();
		}
		var found = body.closures();
		if (found.length > 0)
			closures.push('${haxe.Json.stringify(name)}:[${found.join(",")}]');
	}

	/**
		Records an instance field that holds a value.

		@param name  The field's name.
		@param init  Its initializer as written, or null when it has none.
		@param type  Its type as written, or "" when none is.
		@param typed  Its type as Haxe has it, written or inferred.
		@param constant  The value as JSON of an initializer that reads constants, or null.
	**/
	public function field(name:String, init:Null<Written>, type:String, typed:Type, ?constant:String) {
		var info = ['"init":${haxe.Json.stringify(init == null ? "" : init.codeHash())}', '"type":${haxe.Json.stringify(type)}',
			'"typed":${haxe.Json.stringify(haxe.macro.TypeTools.toString(typed))}'];
		var literal = init == null ? null : init.literal();
		var named = init == null || literal != null ? null : init.enumLiteral(typed);
		if (literal != null)
			info.push('"value":$literal');
		else if (named != null && named.ctor != null)
			info = info.concat(['"enumName":${haxe.Json.stringify(named.enumName)}', '"ctor":${haxe.Json.stringify(named.ctor)}', '"text":${haxe.Json.stringify(named.text)}']);
		else if (named != null)
			info = info.concat(['"value":${named.json}', '"text":${haxe.Json.stringify(named.text)}']);
		else if (constant != null)
			info = info.concat(['"value":$constant', '"text":${haxe.Json.stringify(init.shortText())}']);
		fields.push('${haxe.Json.stringify(name)}:{${info.join(",")}}');
	}

	/**
		Returns the class's `__hot_code__` value, as JSON.

		@return  The value, or null when the class has nothing to compare.
	**/
	public function json():String {
		if (main == null && ctor == null && fields.length == 0 && closures.length == 0)
			return null;
		var info = [];
		if (main != null)
			info.push('"main":${haxe.Json.stringify(main)}');
		if (mainLoops != null)
			info.push('"mainLoops":{"outside":${haxe.Json.stringify(mainLoops.outside)},"loops":[${mainLoops.loops.join(",")}]}');
		if (ctor != null)
			info.push('"ctor":${haxe.Json.stringify(ctor)}');
		info.push('"fields":{${fields.join(",")}}');
		info.push('"closures":{${closures.join(",")}}');
		return '{${info.join(",")}}';
	}
}
#end

/** Represents how a JS hot build was made, for the DevServer to build it again. **/
typedef JsConfig = {
	/** Gets or sets the build's directory, which its paths are relative to. **/
	var cwd:String;

	/**
		Gets or sets the build's whole command line.

		A reload's build uses it, so it writes the same bundle.
	**/
	var args:Array<String>;

	/**
		Gets or sets the project's own class paths, which hold the sources.

		The DevServer watches them and everything below them.
	**/
	var dirs:Array<String>;

	/**
		Gets or sets the class paths inside the project's directory that are not its own (its
		local repository's libraries, in .haxelib/).
	**/
	var ?excluded:Array<String>;

	/** Gets or sets the path of the bundle. **/
	var js:String;

	var mainClass:String;
}

