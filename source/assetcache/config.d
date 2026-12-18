module assetcache.config;

import std.path : buildPath;
import std.process : environment;
import kdl : KdlDocument, KdlValueKind, parseKdl;

import assetcache.about;
import assetcache.store;

struct CacheConfig {
	string storeRoot;
	string systemRoot;
	string intermediary;
	string[string] publishers;
	string[] publishes;
	bool authorityOnly;
	string[] warnings;
}

string defaultUserRoot() {
	version (Windows) {
		auto local = environment.get("LOCALAPPDATA");
		if (local.length) return buildPath(local, "dev-centr", "asset-cache");
		return buildPath(environment.get("USERPROFILE"), "AppData", "Local", "dev-centr", "asset-cache");
	} else {
		auto xdg = environment.get("XDG_CACHE_HOME");
		if (xdg.length) return buildPath(xdg, "dev-centr", "asset-cache");
		return buildPath(environment.get("HOME"), ".cache", "dev-centr", "asset-cache");
	}
}

string defaultSystemRoot() {
	version (Windows) {
		auto pd = environment.get("PROGRAMDATA");
		if (pd.length) return buildPath(pd, "dev-centr", "asset-cache");
		return `C:\ProgramData\dev-centr\asset-cache`;
	} else {
		return "/var/cache/dev-centr/asset-cache";
	}
}

CacheConfig loadConfig(string storeRoot) {
	import std.file : exists, readText;

	CacheConfig cfg;
	cfg.storeRoot = storeRoot;
	auto path = buildPath(storeRoot, "config.kdl");
	if (!exists(path)) return applyEnv(cfg);
	KdlDocument root;
	try {
		root = parseKdl(readText(path));
	} catch (Exception e) {
		cfg.warnings ~= "Could not read config.kdl. Next: fix the file or move it aside. " ~ e.msg;
		return applyEnv(cfg);
	}
	foreach (node; root.nodes) {
		if (node.name == "store" && node.arguments.length && node.arguments[0].kind == KdlValueKind.string_) cfg.storeRoot = node.arguments[0].asString;
		else if (node.name == "systemStore" && node.arguments.length && node.arguments[0].kind == KdlValueKind.string_) cfg.systemRoot = node.arguments[0].asString;
		else if (node.name == "intermediary" && node.arguments.length && node.arguments[0].kind == KdlValueKind.string_) cfg.intermediary = node.arguments[0].asString;
		else if (node.name == "publish" && node.arguments.length && node.arguments[0].kind == KdlValueKind.string_) cfg.publishes ~= node.arguments[0].asString;
		else if (node.name == "authorityOnly" && node.arguments.length && node.arguments[0].kind == KdlValueKind.bool_) cfg.authorityOnly = node.arguments[0].asBool;
		else if (node.name == "publisher" && node.arguments.length >= 2 && node.arguments[0].kind == KdlValueKind.string_ && node.arguments[1].kind == KdlValueKind.string_) {
			cfg.publishers[node.arguments[0].asString] = node.arguments[1].asString;
		} else if (node.name.length) {
			cfg.warnings ~= "Unknown config key \"" ~ node.name ~ "\". Next: remove it. Known keys are store, systemStore, intermediary, publish, publisher, and authorityOnly.";
		}
	}
	return applyEnv(cfg);
}

private CacheConfig applyEnv(CacheConfig cfg) {
	auto store = environment.get("ASSET_CACHE_STORE");
	if (store.length) cfg.storeRoot = store;
	auto system = environment.get("ASSET_CACHE_SYSTEM");
	if (system.length) cfg.systemRoot = system;
	auto mid = environment.get("ASSET_CACHE_INTERMEDIARY");
	if (mid.length) cfg.intermediary = mid;
	return cfg;
}

string debugDump(CacheConfig cfg, Store user) {
	import std.conv : to;

	string system = cfg.systemRoot.length ? cfg.systemRoot : "(not set)";
	string mid = cfg.intermediary.length ? cfg.intermediary : "(not set)";
	string text = versionLine() ~ "\n";
	text ~= "store: " ~ cfg.storeRoot ~ "\n";
	text ~= "system store: " ~ system ~ "\n";
	text ~= "intermediary: " ~ mid ~ "\n";
	if (user !is null) text ~= "blobs: " ~ user.blobCount().to!string ~ "\n";
	text ~= "prune: not in v1, so get and put do not take a whole-store lock\n";
	return text;
}
