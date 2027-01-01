module cli.main;

import std.algorithm : canFind, startsWith;
import std.file : exists, read, write;
import std.json : JSONValue, parseJSON;
import std.stdio : stderr, stdout, writeln;
import std.string : indexOf, split;

import prohelp.config : InterceptConfig;
import prohelp.intercept : intercept, interceptHelp;

import assetcache;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow, runServiceWithLaunchWindow;
import tgc.gcobj;

enum helpText = import("help.kdl");

int main(string[] args) {
	CliLaunchSpec spec;
	spec.toolName = "Asset Cache";
	bool serving = args.length >= 2 && (args[1] == "serve" || args[1] == "listen");
	if (serving)
		return runServiceWithLaunchWindow(spec, () => runAssetCacheCli(args));
	return runCliWithLaunchWindow(spec, () => runAssetCacheCli(args));
}

int runAssetCacheCli(string[] args) {
	auto help = InterceptConfig.fromContent(helpText, "help.kdl");
	if (args.length >= 2 && (args[1] == "-help" || args[1] == "--h")) {
		args = args[0 .. 1] ~ "--help" ~ args[2 .. $];
	}
	auto helpResult = interceptHelp(args, help);
	if (helpResult.consumed)
		return helpResult.exitCode;

	try {
		auto parsed = parseArgs(args);
		if (parsed.command == "version" || parsed.command == "--version") {
			writeln(versionLine());
			return 0;
		}
		auto cfg = prepare(parsed);
		foreach (w; cfg.warnings) stderr.writeln(w);
		if (parsed.command == "doctor") return runDoctor(cfg);
		if (parsed.command == "serve") return runServe(cfg, parsed);
		if (parsed.command == "put") return runPut(cfg, parsed);
		if (parsed.command == "pin") return runPin(cfg, parsed);
		if (parsed.command == "get") return runGet(cfg, parsed);
		if (parsed.command == "show") return runShow(cfg, parsed);
		throw new UsageException("Unknown command \"" ~ parsed.command ~ "\". Next: run asset-cache help.");
	} catch (UsageException e) {
		stderr.writeln(e.msg);
		return 2;
	} catch (NotFoundException e) {
		stderr.writeln(e.msg);
		return 3;
	} catch (CacheException e) {
		stderr.writeln(e.msg);
		return e.code == 0 ? 1 : e.code;
	} catch (Exception e) {
		stderr.writeln(e.msg);
		stderr.writeln("Next: run asset-cache doctor, then retry.");
		return 1;
	}
}

private struct Parsed {
	string command;
	string sub;
	string[] pos;
	bool direct;
	bool json;
	bool authorityOnly;
	string app;
	string file;
	string authority;
	string mediaType;
	string listen;
	string outFile;
	string store;
	string intermediary;
	bool setIntermediary;
	string[string] meta;
	string[string] publishers;
	string[] publish;
}

private Parsed parseArgs(string[] args) {
	Parsed p;
	p.command = args[1];
	auto rest = args[2 .. $];
	if (p.command == "put" && rest.length && (rest[0] == "blob" || rest[0] == "record")) {
		p.sub = rest[0];
		rest = rest[1 .. $];
	}
	for (size_t i = 0; i < rest.length; i++) {
		auto a = rest[i];
		string need(string flag) {
			if (i + 1 >= rest.length) {
				throw new UsageException("Missing a value after " ~ flag ~ ". Next: run asset-cache help.");
			}
			i++;
			return rest[i];
		}
		if (a == "--direct") p.direct = true;
		else if (a == "--json") p.json = true;
		else if (a == "--authority-only") p.authorityOnly = true;
		else if (a == "--app") p.app = need(a);
		else if (a.startsWith("--app=")) p.app = a[6 .. $];
		else if (a == "--file") p.file = need(a);
		else if (a == "--authority") p.authority = need(a);
		else if (a == "--media-type") p.mediaType = need(a);
		else if (a == "--out") p.outFile = need(a);
		else if (a == "--store") p.store = need(a);
		else if (a == "--listen") p.listen = need(a);
		else if (a == "--intermediary") {
			p.intermediary = need(a);
			p.setIntermediary = true;
		} else if (a == "--publish") p.publish ~= need(a);
		else if (a == "--meta") {
			auto pair = need(a);
			auto eq = pair.indexOf("=");
			if (eq < 1) {
				throw new UsageException("--meta needs key=value. Next: --meta spec=https://example/spec");
			}
			p.meta[pair[0 .. eq]] = pair[eq + 1 .. $];
		} else if (a == "--publisher") {
			auto pair = need(a);
			auto eq = pair.indexOf("=");
			if (eq < 1) {
				throw new UsageException("--publisher needs domain=url. Next: --publisher example.test=http://127.0.0.1:9");
			}
			p.publishers[pair[0 .. eq]] = pair[eq + 1 .. $];
		} else if (a.startsWith("-")) {
			throw new UsageException("Unknown flag " ~ a ~ ". Next: run asset-cache help.");
		} else {
			p.pos ~= a;
		}
	}
	return p;
}

private CacheConfig prepare(Parsed p) {
	auto probe = p.store.length ? p.store : defaultUserRoot();
	auto cfg = loadConfig(probe);
	if (p.store.length) cfg.storeRoot = p.store;
	if (p.setIntermediary) cfg.intermediary = p.intermediary;
	foreach (name; p.publish) cfg.publishes ~= name;
	foreach (domain, url; p.publishers) cfg.publishers[domain] = url;
	if (p.authorityOnly) cfg.authorityOnly = true;
	return cfg;
}

private Store openUser(CacheConfig cfg) {
	return Store.open(cfg.storeRoot);
}

private Resolver makeResolver(CacheConfig cfg, Parsed p) {
	auto resolver = new Resolver();
	resolver.user = openUser(cfg);
	if (cfg.systemRoot.length) resolver.system = Store.openSystem(cfg.systemRoot);
	resolver.intermediary = cfg.intermediary;
	resolver.publishers = cfg.publishers;
	resolver.direct = p.direct;
	return resolver;
}

private int runDoctor(CacheConfig cfg) {
	auto store = openUser(cfg);
	stdout.write(debugDump(cfg, store));
	return 0;
}

private int runServe(CacheConfig cfg, Parsed p) {
	auto listen = p.listen.length ? p.listen : "127.0.0.1:8787";
	auto parts = listen.split(":");
	if (parts.length != 2) {
		throw new UsageException("--listen needs host:port, for example 127.0.0.1:8787.");
	}
	import std.conv : to;

	ServeOptions opt;
	opt.store = openUser(cfg);
	opt.publishes = cfg.publishes;
	opt.authorityOnly = cfg.authorityOnly;
	opt.publishers = cfg.publishers;
	opt.identifiesAs = cfg.authorityOnly ? roleAuthority : roleCache;
	auto svc = serveInBackground(opt, parts[0], parts[1].to!ushort);
	if (cfg.authorityOnly) {
		writeln("This window is the publisher for " ~ cfg.publishes.join(", ") ~ ".");
		writeln("It is not a cache for other domains.");
	} else {
		writeln("This window is a cache at " ~ svc.baseUrl ~ ".");
		writeln("It stores copies. The publisher in each record stays the authority.");
		if (cfg.publishes.length) {
			writeln("It is the authority only for: " ~ cfg.publishes.join(", ") ~ ".");
		}
	}
	writeln("Stop it with Ctrl+C.");
	import core.thread : Thread;
	import core.time : dur;

	while (true) Thread.sleep(dur!"seconds"(1));
}

private int runPut(CacheConfig cfg, Parsed p) {
	auto store = openUser(cfg);
	if (p.sub == "blob") {
		if (p.pos.length != 1 && p.file.length == 0) {
			throw new UsageException("put blob needs a file. Next: asset-cache put blob path");
		}
		auto path = p.file.length ? p.file : p.pos[0];
		if (!exists(path)) throw new UsageException("No file at " ~ path ~ ". Next: check the path.");
		auto hash = store.putBlob(cast(ubyte[]) read(path));
		writeln("sha256:" ~ hash);
		stdout.flush();
		stderr.writeln("Stored in the user cache.");
		return 0;
	}
	if (p.sub != "record") {
		throw new UsageException("put needs blob or record. Next: run asset-cache help put.");
	}
	if (p.pos.length != 5) {
		throw new UsageException(
			"put record needs provider catalog name version role. Next: asset-cache help put.");
	}
	if (p.file.length == 0) throw new UsageException("put record needs --file. Next: pass the role file.");
	if (p.authority.length == 0) {
		throw new UsageException("put record needs --authority, the publisher URL. The cache will not invent one.");
	}
	if (!exists(p.file)) throw new UsageException("No file at " ~ p.file ~ ". Next: check the path.");
	auto key = keyFromParts(p.pos[0], p.pos[1], p.pos[2], p.pos[3], p.pos[4]);
	auto bytes = cast(ubyte[]) read(p.file);
	auto hash = store.putBlob(bytes);
	JSONValue md = parseJSON("{}");
	foreach (name, value; p.meta) md[name] = value;
	auto media = p.mediaType.length ? p.mediaType : "application/octet-stream";
	store.putRecord(key, makeRecord(key, hash, p.authority, media, md, "provider"));
	writeln(key.toDisplay());
	writeln(p.authority);
	stdout.flush();
	stderr.writeln("Record stored. The authority URL was kept as given.");
	return 0;
}

private int runPin(CacheConfig cfg, Parsed p) {
	if (p.pos.length != 6) {
		throw new UsageException(
			"pin needs app provider catalog name version role. Next: asset-cache help pin.");
	}
	if (p.file.length == 0) throw new UsageException("pin needs --file. Next: pass the local file.");
	if (!exists(p.file)) throw new UsageException("No file at " ~ p.file ~ ". Next: check the path.");
	auto app = requireApp(p.pos[0]);
	auto key = keyFromParts(p.pos[1], p.pos[2], p.pos[3], p.pos[4], p.pos[5]);
	auto authority = p.authority.length ? p.authority : "local";
	JSONValue md = parseJSON("{}");
	foreach (name, value; p.meta) md[name] = value;
	auto media = p.mediaType.length ? p.mediaType : "application/octet-stream";
	openUser(cfg).pin(app, key, cast(ubyte[]) read(p.file), media, md, authority);
	writeln("local/" ~ app ~ "/" ~ key.toPath());
	stdout.flush();
	stderr.writeln("Pinned for " ~ app ~ ". Other apps do not read it, and it is not downloaded.");
	return 0;
}

private int runGet(CacheConfig cfg, Parsed p) {
	auto got = lookup(cfg, p);
	if (p.outFile.length) {
		write(p.outFile, got.bytes);
		stderr.writeln("Wrote " ~ p.outFile);
	} else {
		stdout.rawWrite(got.bytes);
	}
	stderr.writeln(got.record.key.toDisplay() ~ " from " ~ got.source ~ " (authority " ~ got.record.authority ~ ")");
	return 0;
}

private int runShow(CacheConfig cfg, Parsed p) {
	auto got = lookup(cfg, p);
	if (p.json) {
		writeln(recordToJson(got.record)[0 .. $ - 1]);
		stderr.writeln("source: " ~ got.source);
		return 0;
	}
	writeln(got.record.key.toDisplay());
	writeln("source: " ~ got.source);
	writeln("hash: " ~ got.record.hashPrefixed());
	writeln("authority: " ~ got.record.authority);
	writeln("media type: " ~ got.record.mediaType);
	import std.json : JSONType;

	if (got.record.metadata.type == JSONType.object) {
		foreach (name, value; got.record.metadata.object) {
			writeln(name ~ ": " ~ value.toString());
		}
	}
	return 0;
}

private ResolveResult lookup(CacheConfig cfg, Parsed p) {
	if (p.pos.length != 5) {
		throw new UsageException(
			"That command needs provider catalog name version role. Next: asset-cache help.");
	}
	auto key = keyFromParts(p.pos[0], p.pos[1], p.pos[2], p.pos[3], p.pos[4]);
	return makeResolver(cfg, p).resolve(p.app, key, p.command == "get");
}

private string join(string[] parts, string sep) {
	import std.array : join;
	return parts.join(sep);
}
