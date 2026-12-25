/**
	The dynamic-function test's main class (JS): it replaces two `dynamic` static functions,
	the standard library's `haxe.Log.trace` and `Fmt.label` (with a static function), and
	leaves `Fmt.tag` alone. After each reload the replaced ones are still the program's, and
	the one left alone is the new code's
**/
class Main {
	static function main() {
		var reloader = new hotreload.Reloader();
		haxe.Log.trace = (v, ?infos) -> say('trace $v');
		Fmt.label = Fmt.fancy;
		reloader.afterReload = () -> Game.report();
		Game.report();
	}

	public static function say(line:String)
		js.Syntax.code("console.log({0})", line);
}
