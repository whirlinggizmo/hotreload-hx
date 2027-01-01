/**
	The constants test: edits whose effect is somewhere else than the edit. A constant in another
	file, which statics and fields take their first values from; a function removed while a static
	still holds it; and a loop that never ends, then its fix.

	`seed` also reads the constant, but differs each time it is worked out, so it must be kept.
**/
class Main {
	static var speed = Config.BASE * 2;
	static var seed = Math.random() * Config.BASE;
	static var firstSeed:Float;
	static var hurt = new Enemy();
	static var whole = new Enemy();
	static var held:() -> String;
	static var ticks = 0;

	static function main() {
		var reloader = new hotreload.Reloader();
		reloader.afterReload = () -> report();
		// (As a page does: an error is logged, and the program runs on.)
		js.Syntax.code("process.on('uncaughtException', e => console.log('constants uncaught ' + e.message))");
		firstSeed = seed;
		hurt.hp = 7;
		held = oldOne;
		js.Syntax.code("setInterval({0}, 20)", () -> tick());
		report();
	}

	static function tick() {
		ticks++;
	}

	static function oldOne()
		return "old";

	static function report()
		js.Syntax.code("console.log({0})", 'constants speed=$speed seed=${seed == firstSeed ? "kept" : "lost"} hurt=${hurt.hp} whole=${whole.hp} held=${held()}');
}

class Enemy {
	public var hp = Config.MAX_HP;

	public function new() {}
}
