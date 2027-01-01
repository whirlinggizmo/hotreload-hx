import js.Browser.window;

/**
	The frames test: a page whose loops ask for their next frame in several ways, and whose code
	throws in a frame after one reload and not after the next.
**/
class Main {
	static function main() {
		var reloader = new hotreload.Reloader();
		// A loop the page cancels when it fails, so no reload starts it again.
		var cancelled = 0;
		function third(t:Float) {
			Game.third(t);
			cancelled = window.requestAnimationFrame(third);
		}
		cancelled = window.requestAnimationFrame(third);
		window.addEventListener("error", _ -> window.cancelAnimationFrame(cancelled));
		// A loop that asks for its next frame last, which an error ends.
		function last(t:Float) {
			Game.last(t);
			window.requestAnimationFrame(last);
		}
		window.requestAnimationFrame(last);
		// One that asks first, which goes on by itself.
		function first(t:Float) {
			window.requestAnimationFrame(first);
			Game.first(t);
		}
		window.requestAnimationFrame(first);
		// A frame asked for once, by no other frame: it isn't a loop.
		reloader.afterReload = () -> window.requestAnimationFrame(_ -> Game.once());
		Game.say("v1");
	}
}

class Game {
	static inline var BROKEN = false;
	static inline var VERSION = "v1";

	@:resetOnHotReload static var counts = [0, 0, 0, 0];
	@:resetOnHotReload static var since = 0.0;

	static function count(which:Int) {
		counts[which]++;
		if (BROKEN)
			throw "broken";
	}

	public static function third(t:Float)
		count(2);

	public static function first(t:Float)
		count(1);

	public static function once()
		count(3);

	public static function last(t:Float) {
		count(0);
		if (counts[0] == 30)
			say('$VERSION last=30 first=${Math.abs(counts[1] - 30) <= 2 ? "as many" : Std.string(counts[1])} cancelled=${counts[2] == 0 ? "stopped" : "runs"} once=${counts[3]}');
	}

	public static function say(line:String)
		js.Syntax.code("console.log({0})", "frames-test " + line);
}
