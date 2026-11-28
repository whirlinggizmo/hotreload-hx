// An HTTPS proxy in front of the hotreload-hx dev server, run as one of its sidecars:
//
//   --sidecar '["node", "{hotreload}/tools/tls-proxy.js", "--port", "8443", "--to", "{port}", "--cert", "cert.pem", "--key", "key.pem"]'
//
// It serves HTTPS on --port (8443 by default), on every interface so other devices can reach it,
// and passes each request to the dev server on localhost (--to). The certificate and key come
// from --cert and --key, or from TLS_CERT and TLS_KEY. It stops when its standard input closes,
// which is how the dev server stops its sidecars (so run by hand with its input from /dev/null,
// it stops at once). Node's own modules only: nothing to install.
"use strict";
const fs = require("fs");
const http = require("http");
const https = require("https");

function option(name, fallback) {
	const i = process.argv.indexOf(name);
	return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : fallback;
}

const port = Number(option("--port", "8443"));
const to = Number(option("--to", "8080"));
const certFile = option("--cert", process.env.TLS_CERT);
const keyFile = option("--key", process.env.TLS_KEY);
if (!certFile || !keyFile) {
	console.error("hotreload: tls: needs a certificate and key (--cert and --key, or TLS_CERT and TLS_KEY)");
	process.exit(1);
}

let cert, key;
try {
	cert = fs.readFileSync(certFile);
	key = fs.readFileSync(keyFile);
} catch (e) {
	console.error(`hotreload: tls: cannot read the certificate or key (${e.message})`);
	process.exit(1);
}

// The dev server answers these from 127.0.0.1 only. Every request through here comes from
// 127.0.0.1, so they are refused here, or a page on another device could stop the server. The
// dev server refuses them as well for a request with X-Forwarded-For, which this adds.
const LOCAL_ONLY = ["/__hotreload_stop", "/__hotreload_project"];

// Headers about one connection, which are not passed on to the other.
const PER_CONNECTION = ["connection", "keep-alive", "proxy-connection", "upgrade"];

function passedOn(headers) {
	const result = Object.assign({}, headers);
	for (const name of PER_CONNECTION)
		delete result[name];
	return result;
}

// The dev server closes each connection after its answer, so none is kept for another request.
const agent = new http.Agent({keepAlive: false});

const server = https.createServer({cert, key}, (request, response) => {
	// (Decoded as the dev server decodes it, so /%5F_hotreload_stop is refused too.)
	let path = request.url.split("?")[0];
	try {
		path = decodeURIComponent(path);
	} catch (e) {}
	if (LOCAL_ONLY.includes(path)) {
		response.writeHead(403, {"Content-Type": "text/plain"});
		response.end("from 127.0.0.1 only, on the dev server's own port\n");
		return;
	}
	const headers = passedOn(request.headers);
	const from = request.socket.remoteAddress || "unknown";
	headers["x-forwarded-for"] = headers["x-forwarded-for"] ? `${headers["x-forwarded-for"]}, ${from}` : from;
	headers["x-forwarded-proto"] = "https";
	let answered = false;
	const upstream = http.request({host: "127.0.0.1", port: to, method: request.method, path: request.url, headers, agent}, answer => {
		response.writeHead(answer.statusCode, passedOn(answer.headers));
		answer.on("end", () => answered = true);
		answer.pipe(response);
	});
	upstream.on("error", e => {
		if (response.headersSent) {
			// Part of the answer is sent already. The connection is cut, so it is not taken for whole.
			response.destroy();
			return;
		}
		response.writeHead(502, {"Content-Type": "text/plain"});
		response.end(`hotreload: tls: the dev server on port ${to} did not answer (${e.message})\n`);
	});
	// A long poll ends when the page goes away. Its request to the dev server ends with it.
	response.on("close", () => {
		if (!answered)
			upstream.destroy();
	});
	request.pipe(upstream);
});
// The long poll stays open until a build is ready, so no request times out here.
server.requestTimeout = 0;
server.headersTimeout = 60000;
server.on("error", e => {
	console.error(`hotreload: tls: cannot serve on port ${port} (${e.message})`);
	process.exit(1);
});
server.listen(port, () => console.log(`hotreload: tls: https://localhost:${port}/ (to http://localhost:${to}/)`));

process.stdin.on("end", () => process.exit(0));
process.stdin.on("error", () => process.exit(0));
process.stdin.resume();
