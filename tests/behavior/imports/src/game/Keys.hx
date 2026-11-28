package game;

import game.Box.*;

@:allow(game)
class Keys {
	static function keyOf(name:String):String
		return label() + ":" + name;
}
