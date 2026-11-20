module assetcache.config;

import std.path : buildPath;
import std.process : environment;
import sdlang : Tag, parseSource;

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
	auto path = buildPath(storeRoot, "config.sdl");
	if (!exists(path)) return applyEnv(cfg);
	Tag root;
	try {
		root = parseSource(readText(path));
	} catch (Exception e) {
		cfg.warnings ~= "Could not read config.sdl. Next: fix the file or move it aside. " ~ e.msg;
		return applyEnv(cfg);
	}
	foreach (tag; root.tags) {
		if (tag.name == "store" && tag.values.length) cfg.storeRoot = tag.values[0].get!string;
		else if (tag.name == "systemStore" && tag.values.length) cfg.systemRoot = tag.values[0].get!string;
		else if (tag.name == "intermediary" && tag.values.length) cfg.intermediary = tag.values[0].get!string;
		else if (tag.name == "publish" && tag.values.length) cfg.publishes ~= tag.values[0].get!string;
		else if (tag.name == "authorityOnly" && tag.values.length) cfg.authorityOnly = tag.values[0].get!bool;
		else if (tag.name == "publisher" && tag.values.length >= 2) {
			cfg.publishers[tag.values[0].get!string] = tag.values[1].get!string;
		} else if (tag.name.length) {
			cfg.warnings ~= "Unknown config key \"" ~ tag.name ~ "\". Next: remove it. Known keys are store, systemStore, intermediary, publish, publisher, and authorityOnly.";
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
