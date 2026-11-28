/**
	The code-change test: one edit to what a reload cannot bring in, each said. The main,
	a closure main made, the constructor of an object made before, a field initializer, a
	field's type, and a field renamed. Three enemies made before the reload: one at its first
	values, one the program tuned, and one only a closure holds (no static leads to it).

	The one only a closure holds also listens to an emitter, through a bound method. After the
	reload, a closure removes that listener before anything switches the enemy over, and calls
	an old class's method with no object.
**/
class Main {
	static var enemy:Enemy;
	static var tuned:Enemy;
	static var ticker:() -> String;
	static var peek:() -> String;
	static var unlisten:() -> Int;
	static var detached:() -> String;

	static function main() {
		var reloader = new hotreload.Reloader();
		reloader.afterReload = () -> report();
		enemy = new Enemy();
		tuned = new Enemy();
		tuned.shield = 15;
		tuned.mood = Sleepy;
		tuned.stance = Hold;
		var hidden = new Enemy();
		var emitter = new Emitter();
		emitter.add(hidden.onPing);
		ticker = () -> "tick v1";
		peek = () -> hidden.describe();
		unlisten = () -> {
			emitter.remove(hidden.onPing);
			return emitter.count();
		};
		detached = () -> js.Syntax.code("{0}.prototype.version.call(undefined)", Enemy);
		report();
	}

	// (First, so the hidden enemy is not switched over yet.)
	static function report()
		say('code${extra()} ${ticker()} enemy=[${enemy.describe()}] tuned=[${tuned.describe()}] hidden=[${peek()}]');

	static function extra()
		return "";

	public static function say(line:String)
		js.Syntax.code("console.log({0})", line);
}

class Enemy {
	public var hp:Int;
	public var shield = 10;
	public var mana = 5;
	public var mood = Calm;
	public var stance:Stance = Guard;

	public function new() {
		hp = 3;
	}

	public function describe():String
		return 'hp=$hp shield=$shield mana=${Reflect.field(this, "mana")} energy=${Reflect.field(this, "energy")} mood=$mood stance=$stance';

	public function onPing() {}

	public function version():String
		return "version v1";
}

enum Mood {
	Calm;
	Angry;
	Sleepy;
}

enum abstract Stance(Int) {
	var Guard = 1;
	var Charge = 2;
	var Hold = 3;
}

class Emitter {
	var listeners:Array<() -> Void> = [];

	public function new() {}

	public function add(f:() -> Void)
		listeners.push(f);

	public function remove(f:() -> Void)
		listeners.remove(f);

	public function count():Int
		return listeners.length;
}
