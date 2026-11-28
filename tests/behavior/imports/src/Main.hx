import game.Box;

/**
	The imports test: classes that import each other's statics (`import game.Keys.*` in Box,
	`import game.Box.*` in Keys), and fields whose first values are a bare enum abstract value
	and a call of a static so imported. The box made before the reloads is carried over each
	one, and its fields added by a reload start from their first values, also when the reload
	that added them failed to load and the next one does
**/
class Main {
	static var box:Box;

	static function main() {
		var reloader = new hotreload.Reloader();
		reloader.afterReload = () -> say(box.describe());
		box = new Box();
		if (!game.Late.ready)
			return;
		say(box.describe());
	}

	public static function say(line:String)
		js.Syntax.code("console.log({0})", line);

	public static function fail():Int
		throw "bad init";
}
