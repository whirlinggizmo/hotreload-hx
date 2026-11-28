/**
	The isolation test: a page served with --cross-origin-isolated says whether the browser
	isolated it, which SharedArrayBuffer needs.
**/
class Main {
	static function main() {
		new hotreload.Reloader();
		var isolated:Bool = js.Syntax.code("globalThis.crossOriginIsolated === true");
		var shared:Bool = js.Syntax.code("typeof SharedArrayBuffer == 'function'");
		js.Syntax.code("console.log({0})", 'isolated-test isolated=$isolated shared=$shared');
	}
}
