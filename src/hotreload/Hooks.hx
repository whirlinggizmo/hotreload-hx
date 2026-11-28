package hotreload;

/**
	Provides the reload hooks that a reload calls.

	The hooks are the running code's `@:beforeHotReload` and `@:afterHotReload` functions. The
	build records each class's hooks on the class (`__hot_hooks__`), and they are found through
	the bundle's classes when a reload runs them. Each is looked up by name then, so it runs the
	code the class has at that moment. A hook that throws does not stop the others or the
	reload. Its failure is passed on.
**/
@:keep
class Hooks {
	/**
		Runs the `@:beforeHotReload` hooks.

		@param failed  Receives the name and the error of each hook that throws.
	**/
	public static function runBefore(failed:(String, Dynamic) -> Void)
		run(false, failed);

	/**
		Runs the `@:afterHotReload` hooks.

		@param failed  Receives the name and the error of each hook that throws.
	**/
	public static function runAfter(failed:(String, Dynamic) -> Void)
		run(true, failed);

	static function run(isAfter:Bool, failed:(String, Dynamic) -> Void) {
		#if js
		// Each entry is [isAfter, name, the function's name in its class].
		var hooks:Array<{name:String, hook:() -> Void}> = js.Syntax.code("(() => {
			const found = [];
			if (typeof $hxClasses == 'undefined')
				return found;
			for (const key of Object.keys($hxClasses)) {
				const c = $hxClasses[key];
				if (c != null && Object.prototype.hasOwnProperty.call(c, '__hot_hooks__'))
					for (const h of c.__hot_hooks__)
						if (h[0] == {0})
							found.push({name: h[1], hook: () => c[h[2]]()});
			}
			return found;
		})()", isAfter);
		for (h in hooks)
			try {
				h.hook();
			} catch (e:Dynamic) {
				failed(h.name, e);
			}
		#end
	}
}
