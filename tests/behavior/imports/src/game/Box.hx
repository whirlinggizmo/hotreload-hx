package game;

import game.Keys.*;

enum abstract Fit(Int) {
	var Keep = 1;
	var Cover = 2;
}

@:allow(game)
class Box {
	public final fit:Fit = Keep;
	var names = [keyOf("a")];

	public function new() {}

	public function describe():String
		return 'imports v1 fit=$fit names=$names';

	static function label():String
		return "box";
}
