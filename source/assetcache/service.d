module assetcache.service;

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import std.algorithm : canFind, startsWith;
import std.conv : to;
import std.json : JSONValue, parseJSON;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
import std.string : indexOf, split;

import assetcache.error;
import assetcache.hash;
import assetcache.http;
import assetcache.key;
import assetcache.protocol;
import assetcache.record;
import assetcache.store;

struct ServeOptions {
	Store store;
	/// Domains this process publishes. It is the authority only for these.
	string[] publishes;
	/// When set, refuse to cache any other provider.
	bool authorityOnly;
	/// provider domain -> asset-cache base URL of that publisher.
	string[string] publishers;
	/// Identity role. The intermediary uses `cache`.
	string identifiesAs = roleCache;
}

final class RunningService {
	Store store;
	ServeOptions options;
	ushort port;
	string baseUrl;
	private TcpSocket listener;
	private Thread worker;
	private shared bool stopping;
	private shared uint hits;

	uint hitCount() {
		return atomicLoad(hits);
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
}

RunningService serveInBackground(ServeOptions options, string host = "127.0.0.1", ushort port = 0) {
	if (options.store is null) {
		throw new UsageException("serve needs a store. Next: open a user store and pass it.");
	}
	auto svc = new RunningService();
	svc.store = options.store;
	svc.options = options;
	if (svc.options.identifiesAs.length == 0) svc.options.identifiesAs = roleCache;

	auto listener = new TcpSocket();
	listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
	try {
		listener.bind(new InternetAddress(host, port));
		listener.listen(32);
	} catch (Exception e) {
		throw new CacheException(
			"Could not listen on " ~ host ~ ":" ~ port.to!string ~ ". Next: choose another port. " ~ e.msg, 1);
	}
	auto local = cast(InternetAddress) listener.localAddress();
	svc.port = local.port;
	svc.baseUrl = "http://" ~ host ~ ":" ~ svc.port.to!string;
	svc.listener = listener;
	svc.worker = new Thread({
		acceptLoop(svc);
	});
	svc.worker.start();
	return svc;
}

private void closeQuiet(Socket socket) {
	if (socket is null) return;
	try {
		socket.close();
	} catch (Exception) {
	}
}

private void acceptLoop(RunningService svc) {
	import core.time : dur;

	while (!atomicLoad(svc.stopping)) {
		Socket incoming;
		try {
			incoming = svc.listener.accept();
		} catch (Exception e) {
			if (!atomicLoad(svc.stopping)) {
				import std.stdio : stderr;

				stderr.writeln("asset-cache accept: ", e.msg);
			}
			break;
		}
		if (incoming is null || atomicLoad(svc.stopping)) {
			closeQuiet(incoming);
			break;
		}
		scope (exit) closeQuiet(incoming);
		try {
			incoming.blocking = true;
			atomicOp!"+="(svc.hits, 1);
			auto req = readHttpRequest(incoming);
			auto res = dispatch(svc, req);
			writeHttpResponse(incoming, res);
		} catch (Exception e) {
			if (atomicLoad(svc.stopping)) break;
			try {
				writeHttpResponse(incoming, textResponse(500, e.msg ~ "\n", roleCache));
			} catch (Exception) {
			}
		}
	}
}

private HttpMessage dispatch(RunningService svc, HttpMessage req) {
	auto path = routePath(req.target);
	auto parts = path.split("/");
	if (parts.length && parts[0].length == 0) parts = parts[1 .. $];
	try {
		if (req.method == "GET" && parts.length == 2 && parts[0] == "v1" && parts[1] == "identity") {
			return identity(svc);
		}
		if (parts.length == 3 && parts[0] == "v1" && parts[1] == "blobs") {
			return blobRoute(svc, req, normalizeHash(parts[2]));
		}
		if (parts.length >= 2 && parts[0] == "v1" && parts[1] == "records") {
			return recordRoute(svc, req, parts[2 .. $]);
		}
	} catch (NotFoundException e) {
		return textResponse(404, e.msg ~ "\n", roleCache);
	} catch (IntegrityException e) {
		return textResponse(502, e.msg ~ "\n", roleCache);
		} catch (CacheException e) {
			auto status = e.code == 3 ? 404 : (e.code >= 4 ? 502 : 400);
			return textResponse(status, e.msg ~ "\n", roleCache);
		}
	return textResponse(404,
		"No route for that path. Next: use /v1/blobs/<hash> or /v1/records/<provider>/<catalog>/<name>/<version>/<role>.\n",
		svc.options.identifiesAs);
}

private HttpMessage identity(RunningService svc) {
	JSONValue[] pubs;
	foreach (p; svc.options.publishes) pubs ~= JSONValue(p);
	JSONValue body = parseJSON("{}");
	body["protocol"] = protocolId;
	body["identifiesAs"] = svc.options.authorityOnly ? roleAuthority : roleCache;
	body["publishes"] = pubs;
	body["note"] = identityNote;
	auto role = svc.options.authorityOnly ? roleAuthority : roleCache;
	return bytesResponse(200, "application/json", cast(ubyte[])(body.toPrettyString() ~ "\n"), role, "");
}

private HttpMessage blobRoute(RunningService svc, HttpMessage req, string hash) {
	if (req.method == "PUT") {
		svc.store.publishBytes(hash, req.body);
		return textResponse(200, "stored " ~ hash ~ "\n", roleForProvider(svc, ""));
	}
	if (req.method != "GET") {
		return textResponse(400, "Blobs accept GET and PUT. Next: use one of those.\n", roleCache);
	}
	if (svc.store.hasBlob(hash)) {
		return bytesResponse(200, "application/octet-stream", svc.store.getBlob(hash), roleCache, req.header(headerAuthority));
	}
	if (svc.options.authorityOnly) {
		return textResponse(404,
			"This publisher does not have blob " ~ hash ~ ". It will not fetch it from somewhere else.\n",
			roleAuthority);
	}
	auto authority = req.header(headerAuthority);
	auto base = cacheBaseFromAuthority(authority);
	if (base.length == 0) {
		return textResponse(404,
			"This cache does not have blob " ~ hash ~ ". Next: send the record authority URL in " ~ headerAuthority ~ ".\n",
			roleCache);
	}
	auto upstream = httpExchange("GET", joinUrl(base, "/v1/blobs/" ~ hash), null, null);
	if (upstream.status == 404) {
		return textResponse(404, "The publisher does not have blob " ~ hash ~ ".\n", roleCache, authority);
	}
	if (upstream.status != 200) {
		return textResponse(502, "The publisher returned " ~ upstream.status.to!string ~ " for blob " ~ hash ~ ".\n", roleCache, authority);
	}
	try {
		svc.store.publishBytes(hash, upstream.body);
	} catch (IntegrityException e) {
		return textResponse(502, e.msg ~ "\n", roleCache, authority);
	}
	return bytesResponse(200, "application/octet-stream", upstream.body, roleCache, authority);
}

private HttpMessage recordRoute(RunningService svc, HttpMessage req, string[] rest) {
	bool content = false;
	if (rest.length == 6 && rest[5] == "content") {
		content = true;
		rest = rest[0 .. 5];
	}
	if (rest.length != 5) {
		return textResponse(400,
			"A record URL is /v1/records/<provider>/<catalog>/<name>/<version>/<role>. Next: check the key.\n",
			roleCache);
	}
	CacheKey key;
	try {
		key = keyFromParts(rest[0], rest[1], rest[2], rest[3], rest[4]);
	} catch (UsageException e) {
		return textResponse(400, e.msg ~ "\n", roleCache);
	}
	auto role = roleForProvider(svc, key.provider);
	if (svc.options.authorityOnly && !isPublished(svc, key.provider)) {
		return textResponse(404,
			"This server is the authority for its own namespaces only. It is not a cache for " ~ key.provider ~ ".\n",
			roleAuthority);
	}
	if (req.method == "PUT" && !content) return putRecordHttp(svc, key, req, role);
	if (req.method != "GET") {
		return textResponse(400, "Records accept GET and PUT. Next: use one of those.\n", role);
	}
	Record rec;
	bool found = svc.store.tryGetRecord(key, rec);
	if (!found) {
		if (isPublished(svc, key.provider) || svc.options.authorityOnly) {
			return textResponse(404,
				"No record for " ~ key.toDisplay() ~ ". This publisher did not create one.\n", roleAuthority);
		}
		rec = fetchUpstreamRecord(svc, key);
	}
	if (content) return serveRole(svc, rec, role);
	return bytesResponse(200, "application/json", cast(ubyte[]) recordToJson(rec), role, rec.authority);
}

private HttpMessage putRecordHttp(RunningService svc, CacheKey key, HttpMessage req, string role) {
	auto rec = recordFromJson(cast(string) req.body);
	if (rec.provider.length && rec.provider != key.provider) {
		return textResponse(400,
			"The record provider does not match the URL. Next: keep the publisher domain. This cache will not rewrite it.\n",
			role);
	}
	rec.provider = key.provider;
	rec.catalog = key.catalog;
	rec.name = key.name;
	rec.ver = key.ver;
	rec.role = key.role;
	if (rec.authority.length == 0) {
		if (role == roleAuthority) {
			rec.authority = svc.baseUrl ~ "/v1/records/" ~ key.toPath();
		} else {
			return textResponse(400,
				"A record needs an authority URL. Next: set the publisher URL. This cache will not invent one.\n",
				roleCache);
		}
	}
	rec.scopeName = "provider";
	svc.store.putRecord(key, rec);
	return bytesResponse(200, "application/json", cast(ubyte[]) recordToJson(rec), role, rec.authority);
}

private HttpMessage serveRole(RunningService svc, Record rec, string role) {
	if (!svc.store.hasBlob(rec.hashHex)) {
		if (svc.options.authorityOnly || role == roleAuthority) {
			return textResponse(404,
				"The record names blob " ~ rec.hashHex ~ " but this publisher does not have those bytes.\n",
				roleAuthority, rec.authority);
		}
		auto base = cacheBaseFromAuthority(rec.authority);
		if (base.length == 0) {
			return textResponse(502,
				"The record authority URL does not name an asset-cache base. Next: use a URL that contains /v1/records/.\n",
				roleCache, rec.authority);
		}
		auto upstream = httpExchange("GET", joinUrl(base, "/v1/blobs/" ~ rec.hashHex), null, null);
		if (upstream.status != 200) {
			return textResponse(502,
				"The publisher did not return blob " ~ rec.hashHex ~ ". Next: check " ~ rec.authority ~ ".\n",
				roleCache, rec.authority);
		}
		try {
			svc.store.publishBytes(rec.hashHex, upstream.body);
		} catch (IntegrityException e) {
			return textResponse(502, e.msg ~ "\n", roleCache, rec.authority);
		}
	}
	auto bytes = svc.store.getBlob(rec.hashHex);
	auto type = rec.mediaType.length ? rec.mediaType : "application/octet-stream";
	return bytesResponse(200, type, bytes, role, rec.authority);
}

private Record fetchUpstreamRecord(RunningService svc, CacheKey key) {
	auto base = publisherBase(svc, key.provider);
	auto res = httpExchange("GET", joinUrl(base, "/v1/records/" ~ key.toPath()), null, null);
	if (res.status == 404) {
		throw new NotFoundException(
			"No record for " ~ key.toDisplay() ~ " at the publisher. Next: check the key.");
	}
	if (res.status != 200) {
		throw new CacheException(
			"The publisher returned " ~ res.status.to!string ~ " for " ~ key.toDisplay() ~ ". Next: retry or go direct.", 4);
	}
	auto rec = recordFromJson(cast(string) res.body);
	if (rec.provider.length && rec.provider != key.provider) {
		throw new IntegrityException(
			"The publisher record names " ~ rec.provider ~ " but the request was " ~ key.provider ~ ". This cache did not rewrite it.");
	}
	if (rec.authority.length == 0) {
		throw new IntegrityException(
			"The publisher record has no authority URL. This cache did not invent one.");
	}
	rec.provider = key.provider;
	rec.catalog = key.catalog;
	rec.name = key.name;
	rec.ver = key.ver;
	rec.role = key.role;
	rec.scopeName = "provider";
	svc.store.putRecord(key, rec);
	return rec;
}

private bool isPublished(RunningService svc, string provider) {
	return svc.options.publishes.canFind(provider);
}

private string roleForProvider(RunningService svc, string provider) {
	if (provider.length && isPublished(svc, provider)) return roleAuthority;
	if (svc.options.authorityOnly) return roleAuthority;
	return roleCache;
}

private string publisherBase(RunningService svc, string provider) {
	if (auto p = provider in svc.options.publishers) return *p;
	return "https://" ~ provider ~ "/.well-known/asset-cache";
}

private string routePath(string target) {
	auto q = target.indexOf("?");
	if (q >= 0) target = target[0 .. q];
	enum prefix = "/.well-known/asset-cache";
	if (target.startsWith(prefix)) target = target[prefix.length .. $];
	return target;
}
