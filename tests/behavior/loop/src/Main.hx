/**
	The loop test: main runs a `while` loop of its own, as a frame loop does (this one ends,
	so node can go on), and a `for` loop of setup. An edit inside each is said differently.
**/
class Main {
	static var frames = 0;

	static function main() {
		var reloader = new hotreload.Reloader();
		reloader.afterReload = () -> say("loop reloaded");
		for (i in 0...2)
			say("setup v1");
		while (frames < 1) {
			frames++;
			say("frame v1");
		}
	}

	static function say(line:String)
		js.Syntax.code("console.log({0})", line);
}
