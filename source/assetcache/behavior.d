module assetcache.behavior;

version (unittest):

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : MonoTime, dur;
import std.algorithm : canFind;
import std.file : exists, read, readText, rmdirRecurse, tempDir, write;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.socket : Socket;
import std.uuid : randomUUID;

import assetcache.hash;
import assetcache.http;
import assetcache.key;
import assetcache.protocol;
import assetcache.record;
import assetcache.resolve;
import assetcache.service;
import assetcache.store;

private string scratch() {
	auto dir = buildPath(tempDir(), "asset-cache-" ~ randomUUID.toString());
	return dir;
}

private void waitFlag(shared(int)* flag, string why) {
	auto start = MonoTime.currTime;
	while (atomicLoad(*flag) == 0) {
		if (MonoTime.currTime - start > dur!"seconds"(3)) {
			assert(0, why);
		}
		Thread.sleep(dur!"msecs"(10));
	}
}

unittest {
	auto dir = scratch();
	scope (exit) () {
		if (exists(dir)) rmdirRecurse(dir);
	}();
	auto store = Store.open(dir);
	auto bytes = cast(ubyte[]) "blob-one";
	auto hash = store.putBlob(bytes);
	assert(store.getBlob(hash) == bytes);
	assert(store.putBlob(bytes) == hash);
	assert(store.blobCount() == 1);
	assert(!store.storeLockExists());

	auto other = cast(ubyte[]) "blob-two";
	auto hashOther = sha256Hex(other);
	assert(hashOther != hash);
	auto held = store.acquireBlobLock(hash);
	shared int readerDone;
	auto reader = new Thread({
		auto got = store.getBlob(hash);
		assert(got == bytes);
		atomicStore(readerDone, 1);
	});
	reader.start();
	waitFlag(&readerDone, "a reader blocked on a blob lock");
	reader.join();

	shared int otherDone;
	auto publisher = new Thread({
		store.putBlob(other);
		atomicStore(otherDone, 1);
	});
	publisher.start();
	waitFlag(&otherDone, "a different hash blocked on another hash lock");
	publisher.join();
	held.release();
	assert(store.getBlob(hashOther) == other);
	assert(store.blobCount() == 2);

	shared int aDone, bDone;
	auto a = new Thread({
		store.putBlob(bytes);
		atomicStore(aDone, 1);
	});
	auto b = new Thread({
		store.putBlob(bytes);
		atomicStore(bDone, 1);
	});
	a.start();
	b.start();
	waitFlag(&aDone, "first same-hash publish did not finish");
	waitFlag(&bDone, "second same-hash publish did not finish");
	a.join();
	b.join();
	assert(store.blobCount() == 2);
	assert(store.getBlob(hash) == bytes);

	auto key = keyFromParts("devcentr.org", "grammars", "asciidoc", "1.2", "url");
	auto authority = "https://devcentr.org/.well-known/asset-cache/v1/records/grammars/asciidoc/1.2/url";
	JSONValue md = parseJSON(`{"spec":"https://docs.asciidoctor.org/asciidoc/latest/","note":"keep-me"}`);
	auto rec = makeRecord(key, hash, authority, "text/plain", md, "provider");
	store.putRecord(key, rec);
	Record loaded;
	assert(store.tryGetRecord(key, loaded));
	assert(loaded.authority == authority);
	assert(loaded.metadata["note"].str == "keep-me");
	assert(!store.storeLockExists());

	auto otherKey = keyFromParts("devcentr.org", "grammars", "asciidoc", "1.2", "title");
	auto holdRec = store.acquireRecordLock(key);
	shared int recDone;
	auto recThread = new Thread({
		auto title = makeRecord(otherKey, hash, authority, "text/plain", parseJSON("{}"), "provider");
		store.putRecord(otherKey, title);
		atomicStore(recDone, 1);
	});
	recThread.start();
	waitFlag(&recDone, "a second record blocked on the first record lock");
	recThread.join();
	holdRec.release();

	auto sys = Store.open(buildPath(dir, "system-ro"), true);
	bool threw;
	try {
		sys.putBlob(bytes);
	} catch (Exception) {
		threw = true;
	}
	assert(threw);
}

unittest {
	auto root = scratch();
	scope (exit) () {
		if (exists(root)) rmdirRecurse(root);
	}();
	auto bytes = cast(ubyte[]) "published-role";
	auto key = keyFromParts("example.test", "grammars", "asciidoc", "1.2", "url");
	auto authStore = Store.open(buildPath(root, "authority"));
	auto hash = authStore.putBlob(bytes);
	auto auth = serveInBackground(ServeOptions(authStore, ["example.test"], true, null, roleAuthority));
	scope (exit) auth.stop();
	auto authorityUrl = auth.baseUrl ~ "/v1/records/" ~ key.toPath();
	JSONValue md = parseJSON(`{"spec":"https://docs.asciidoctor.org/asciidoc/latest/","referenceImplementation":"https://github.com/asciidoctor/asciidoctor"}`);
	authStore.putRecord(key, makeRecord(key, hash, authorityUrl, "text/plain", md, "provider"));

	auto id = httpExchange("GET", auth.baseUrl ~ "/v1/identity", null, null);
	assert(id.status == 200, cast(string) id.body);
	assert((cast(string) id.body).canFind("not a Nix binary cache"));
	assert(id.header(headerRole) == roleAuthority);

	ServeOptions cacheOpt;
	cacheOpt.store = Store.open(buildPath(root, "intermediary"));
	cacheOpt.identifiesAs = roleCache;
	cacheOpt.publishers["example.test"] = auth.baseUrl;
	auto mid = serveInBackground(cacheOpt);
	scope (exit) mid.stop();
	auto cacheId = httpExchange("GET", mid.baseUrl ~ "/v1/identity", null, null);
	assert((cast(string) cacheId.body).canFind(`"identifiesAs": "cache"`));
	assert((cast(string) cacheId.body).canFind("not a Nix binary cache"));
	assert(cacheId.header(headerRole) == roleCache);

	auto client = new Resolver();
	client.user = Store.open(buildPath(root, "client"));
	client.intermediary = mid.baseUrl;
	auto got = client.resolve("", key, true);
	assert(got.source == "intermediary");
	assert(got.bytes == bytes);
	assert(got.record.authority == authorityUrl);
	assert(!got.record.authority.canFind(mid.baseUrl));
	assert(got.record.metadata["referenceImplementation"].str == "https://github.com/asciidoctor/asciidoctor");

	auto content = httpExchange("GET", mid.baseUrl ~ "/v1/records/" ~ key.toPath() ~ "/content", null, null);
	assert(content.status == 200);
	assert(content.body == bytes);
	assert(content.header(headerAuthority) == authorityUrl);
	assert(content.header(headerRole) == roleCache);

	auto whole = httpExchange("GET", mid.baseUrl ~ "/v1/blobs/" ~ hash, null, null);
	assert(whole.status == 200);
	assert(whole.body == bytes);

	ServeOptions trapOpt;
	trapOpt.store = Store.open(buildPath(root, "trap"));
	trapOpt.publishers["example.test"] = auth.baseUrl;
	auto trap = serveInBackground(trapOpt);
	scope (exit) trap.stop();
	auto beforeTrap = trap.hitCount();
	auto direct = new Resolver();
	direct.user = Store.open(buildPath(root, "direct-client"));
	direct.intermediary = trap.baseUrl;
	direct.direct = true;
	direct.publishers["example.test"] = auth.baseUrl;
	auto skipped = direct.resolve("", key, true);
	assert(skipped.source == "authority");
	assert(skipped.record.authority == authorityUrl);
	assert(skipped.bytes == bytes);
	assert(trap.hitCount() == beforeTrap);

	auto pinned = new Resolver();
	pinned.user = Store.open(buildPath(root, "pin-client"));
	pinned.intermediary = trap.baseUrl;
	pinned.publishers["example.test"] = auth.baseUrl;
	auto pinBytes = cast(ubyte[]) "local-override";
	pinned.user.pin("editor", key, pinBytes, "text/plain", parseJSON("{}"), "local");
	auto hitsBefore = trap.hitCount();
	auto authHits = auth.hitCount();
	auto pinGot = pinned.resolve("editor", key, true);
	assert(pinGot.source == "pin");
	assert(pinGot.bytes == pinBytes);
	assert(trap.hitCount() == hitsBefore);
	assert(auth.hitCount() == authHits);
	auto otherApp = pinned.resolve("other-app", key, true);
	assert(otherApp.bytes == bytes);
	assert(otherApp.source != "pin");
	assert(otherApp.record.authority == authorityUrl);

	auth.stop();
	auto second = new Resolver();
	second.user = Store.open(buildPath(root, "client-2"));
	second.intermediary = mid.baseUrl;
	auto again = second.resolve("", key, true);
	assert(again.bytes == bytes);
	assert(again.record.authority == authorityUrl);
	assert(!again.record.authority.canFind(mid.baseUrl));
}

unittest {
	auto root = scratch();
	scope (exit) () {
		if (exists(root)) rmdirRecurse(root);
	}();
	auto fx = new BadPublisher();
	fx.start();
	scope (exit) fx.stop();
	auto key = keyFromParts("bad.test", "grammars", "asciidoc", "1.2", "url");
	auto hash = sha256Hex(cast(ubyte[]) "real-bytes");
	auto authorityUrl = fx.baseUrl ~ "/v1/records/" ~ key.toPath();
	fx.recordBody = recordToJson(makeRecord(key, hash, authorityUrl, "text/plain", parseJSON("{}"), "provider"));
	fx.blobBody = cast(ubyte[]) "nope";

	ServeOptions cacheOpt;
	cacheOpt.store = Store.open(buildPath(root, "cache"));
	cacheOpt.publishers["bad.test"] = fx.baseUrl;
	auto mid = serveInBackground(cacheOpt);
	scope (exit) mid.stop();
	auto res = httpExchange("GET", mid.baseUrl ~ "/v1/records/" ~ key.toPath() ~ "/content", null, null);
	assert(res.status == 502);
	assert(cacheOpt.store.blobCount() == 0);
	assert(res.header(headerAuthority) == authorityUrl);
	assert((cast(string) res.body).canFind("not hash"));
}

unittest {
	assert(exists("examples/grammars/asciidoc/1.2/url"));
	assert(exists("examples/grammars/asciidoc/1.2/url.record.json"));
	auto bytes = cast(ubyte[]) read("examples/grammars/asciidoc/1.2/url");
	auto rec = recordFromJson(readText("examples/grammars/asciidoc/1.2/url.record.json"));
	auto key = keyFromParts("devcentr.org", "grammars", "asciidoc", "1.2", "url");
	assert(rec.provider == key.provider);
	assert(rec.catalog == "grammars");
	assert(rec.name == "asciidoc");
	assert(rec.ver == "1.2");
	assert(rec.role == "url");
	assert(rec.hashHex == sha256Hex(bytes));
	assert(rec.authority == "https://devcentr.org/.well-known/asset-cache/v1/records/grammars/asciidoc/1.2/url");
	assert(rec.metadata["spec"].str == "https://docs.asciidoctor.org/asciidoc/latest/");
	assert(rec.metadata["referenceImplementation"].str == "https://github.com/asciidoctor/asciidoctor");
	auto store = Store.open(scratch());
	scope (exit) () {
		if (exists(store.root)) rmdirRecurse(store.root);
	}();
	store.putBlob(bytes);
	store.putRecord(key, rec);
	Record loaded;
	assert(store.tryGetRecord(key, loaded));
	assert(loaded.authority == rec.authority);
}

version (unittest)
private final class BadPublisher {
	ushort port;
	string baseUrl;
	string recordBody;
	ubyte[] blobBody;
	private import std.socket : TcpSocket;
	private TcpSocket listener;
	private Thread worker;
	private shared bool stopping;

	void start() {
		import std.conv : to;
		import std.socket : InternetAddress, SocketOption, SocketOptionLevel;

		listener = new TcpSocket();
		listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
		listener.bind(new InternetAddress("127.0.0.1", cast(ushort) 0));
		listener.listen(8);
		auto local = cast(InternetAddress) listener.localAddress();
		port = local.port;
		baseUrl = "http://127.0.0.1:" ~ port.to!string;
		worker = new Thread(&loop);
		worker.start();
	}

	void stop() {
		atomicStore(stopping, true);
		if (listener !is null) {
			try {
				listener.close();
			} catch (Exception) {
			}
		}
		if (worker !is null && worker.isRunning) worker.join();
	}

	private void loop() {
		import std.socket : Socket;

		while (!atomicLoad(stopping)) {
			Socket incoming;
			try {
				incoming = listener.accept();
			} catch (Exception e) {
				if (!atomicLoad(stopping)) {
					import std.stdio : stderr;

					stderr.writeln("fixture accept: ", e.msg);
				}
				break;
			}
			if (incoming is null || atomicLoad(stopping)) {
				closeFixture(incoming);
				break;
			}
			scope (exit) closeFixture(incoming);
			try {
				incoming.blocking = true;
				auto req = readHttpRequest(incoming);
				HttpMessage res;
				if (req.target.canFind("/v1/blobs/")) {
					res = bytesResponse(200, "application/octet-stream", blobBody, roleAuthority, "");
				} else {
					res = bytesResponse(200, "application/json", cast(ubyte[]) recordBody, roleAuthority, "");
				}
				writeHttpResponse(incoming, res);
			} catch (Exception) {
			}
		}
	}
}

private void closeFixture(Socket socket) {
	if (socket is null) return;
	try {
		socket.close();
	} catch (Exception) {
	}
}
