package hotreload;

/** What a page, a worker or a node program says of itself (`JsSwap.report`). **/
private typedef Page = {
	/** The build it runs. **/
	runs:Int,

	/** Whether it drew frames without an error since it loaded that build. **/
	frames:Bool,

	/** Whether an error ended its frames. **/
	stopped:Bool,

	/** The build it couldn't load, or -1. **/
	refused:Int,

	errors:Array<String>,
	notes:Array<String>,

	/** When it loaded what it runs, and when its last poll was answered. **/
	loaded:Float,

	answered:Float,

	/** Its polls waiting for an answer. **/
	polls:Int
};

/**
	Tells whether the last save is running, for a script, an editor or an agent that can't see the page.

	`DevServer` answers `/__hotreload_status` with it, as JSON:

	- `ok`: true when the last save is running and hasn't failed.
	- `state`: one of
	  - `building`: a save is being built.
	  - `failed`: the last save doesn't compile. `errors` has the compiler's messages.
	  - `no page`: it is built, and no page is open to run it.
	  - `loading`: the page doesn't have it yet.
	  - `refused`: the page couldn't load it, and runs the build before.
	  - `stopped`: an error ended the program's frames. They go on after the next reload.
	  - `errors`: it runs, and there were errors.
	  - `loaded`: it is loaded, and nothing was drawn since (a hidden page, or a program without frames).
	  - `running`: it is loaded, and draws frames without an error.
	- `message`: the same as a sentence.
	- `built` and `running`: the latest build's number, and the one the page runs (null without one). The first is 0.
	- `errors`: the compiler's messages, or the page's errors since it loaded what it runs.
	- `notes`: what the reload said of what it reset, kept or couldn't bring in.
	- `pages`: how many pages, workers and node programs are open.
**/
class Status {
	/** How long a page may take to load a build, or to draw a frame of it, before a status stops waiting for it. **/
	static inline var PATIENCE = 10.0;

	static inline var FRAME_PATIENCE = 2.0;

	/** How many messages of a kind are kept. **/
	static inline var MOST = 50;

	var pages = new Map<String, Page>();

	public function new() {}

	static function now():Float
		return haxe.Timer.stamp();

	function page(id:String):Page {
		var page = pages.get(id);
		if (page == null)
			pages.set(id, page = {runs: -1, frames: false, stopped: false, refused: -1, errors: [], notes: [], loaded: now(), answered: now(), polls: 0});
		return page;
	}

	/** Notes that a page asks for the next build, and waits. **/
	public function opened(id:String)
		page(id).polls++;

	/** Notes that a page's poll was answered. It asks again at once, or loads a build first. **/
	public function answered(id:String) {
		var page = page(id);
		page.polls--;
		page.answered = now();
	}

	/** Notes that a page went away with its poll. **/
	public function closed(id:String)
		pages.remove(id);

	/**
		Takes what a page says.

		@return  A new error's first line, for the terminal, or null.
	**/
	public function heard(id:String, said:{kind:String, version:Int, ?text:String}):Null<String> {
		var page = page(id);
		page.answered = now();
		switch (said.kind) {
			case "loaded":
				page.runs = said.version;
				page.loaded = now();
				page.refused = -1;
				page.frames = page.stopped = false;
				page.errors = [];
			case "reloading":
				page.notes = [];
			case "frames":
				page.frames = true;
			case "stopped":
				page.stopped = true;
			case "note" if (page.notes.length < MOST):
				page.notes.push(said.text);
			case "refused" | "error" if (page.errors.length < MOST):
				if (said.kind == "refused") {
					page.refused = said.version;
					page.errors = [];
				}
				page.errors.push(said.text);
				return said.text.split("\n")[0];
			default:
		}
		return null;
	}

	/** The pages open. One that is gone without a word, between two polls, is left out after a while. **/
	function open():Array<Page> {
		for (id in [for (id in pages.keys()) id])
			if (pages.get(id).polls <= 0 && now() - pages.get(id).answered > 30)
				pages.remove(id);
		return [for (page in pages) page];
	}

	static function stateOf(page:Page, version:Int):String {
		return page.refused == version ? "refused" : page.runs < version ? "loading" : page.stopped ? "stopped" : page.errors.length > 0 ? "errors" : page.frames ? "running" : "loaded";
	}

	/** Returns whether every page has run a build, or failed to, or has taken too long. **/
	public function settled(version:Int, builtAt:Float):Bool {
		for (page in open())
			switch (stateOf(page, version)) {
				case "loading" if (now() - Math.max(builtAt, page.loaded) < PATIENCE):
					return false;
				case "loaded" if (now() - page.loaded < FRAME_PATIENCE):
					return false;
				// (The error itself is said a moment after.)
				case "stopped" if (page.errors.length == 0 && now() - page.loaded < FRAME_PATIENCE):
					return false;
				default:
			}
		return true;
	}

	/** Returns the status (the class's comment), of the worst page if there are more. **/
	public function status(version:Int, building:Bool, failed:Bool, buildErrors:Array<String>) {
		var open = open();
		var state = "no page", errors = [], notes = [], running:Null<Int> = null;
		var order = ["no page", "loaded", "running", "errors", "stopped", "loading", "refused"];
		for (page in open) {
			var its = stateOf(page, version);
			if (order.indexOf(its) > order.indexOf(state))
				state = its;
			if (page.runs >= 0 && (running == null || page.runs < running))
				running = page.runs;
			for (e in page.errors)
				if (!errors.contains(e))
					errors.push(e);
			for (n in page.notes)
				if (!notes.contains(n))
					notes.push(n);
		}
		if (building)
			state = "building";
		else if (failed) {
			state = "failed";
			errors = buildErrors;
		}
		var still = running == null ? "no page is open" : 'the page runs version $running';
		var message = switch (state) {
			case "building": 'the last save is being built; $still';
			case "failed": 'the last save does not compile; $still';
			case "no page": 'version $version is built; no page is open to run it';
			case "loading": 'version $version is built; the page has not loaded it ($still)';
			case "refused": 'the page could not load version $version; $still';
			case "stopped": 'version $version stopped at an error in a frame; the next save that reloads goes on from there';
			case "errors": 'version $version is running, with errors';
			case "loaded": 'version $version is loaded; nothing was drawn since (a hidden page, or a program without frames)';
			default: 'version $version is running';
		}
		return {ok: state == "running" || state == "loaded", state: state, message: message, built: version, running: running,
			errors: errors, notes: notes, pages: open.length};
	}
}
