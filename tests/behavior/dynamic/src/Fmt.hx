class Fmt {
	/** replaced by the main class with `fancy` **/
	public static dynamic function label(s:String):String
		return 'plain v1 $s';

	/** never replaced: the new code's after a reload **/
	public static dynamic function tag():String
		return "tag v1";

	public static function fancy(s:String):String
		return 'fancy v1 $s';
}
