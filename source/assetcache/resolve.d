module assetcache.resolve;

import std.conv : to;

import assetcache.error;
import assetcache.http;
import assetcache.key;
import assetcache.protocol;
import assetcache.record;
import assetcache.store;

struct ResolveResult {
	Record record;
	ubyte[] bytes;
	/// `pin`, `user`, `system`, `intermediary`, or `authority`.
	string source;
}

final class Resolver {
	Store user;
	Store system;
	string intermediary;
	string[string] publishers;
	bool direct;

	ResolveResult resolve(string app, CacheKey key, bool withBytes) {
		if (user is null) {
			throw new UsageException("Resolve needs a user store. Next: open the user-wide store.");
		}
		if (app.length) {
			Record pinRec;
			if (user.tryGetPin(app, key, pinRec)) {
				ResolveResult result;
				result.record = pinRec;
				result.source = "pin";
				if (withBytes) result.bytes = pinBytes(pinRec);
				return result;
			}
		}
		Record rec;
		if (user.tryGetRecord(key, rec)) {
			return finish("user", rec, withBytes);
		}
		if (system !is null && system.tryGetRecord(key, rec)) {
			user.putRecord(key, rec);
			if (withBytes && system.hasBlob(rec.hashHex)) {
				auto bytes = system.getBlob(rec.hashHex);
				user.publishBytes(rec.hashHex, bytes);
				ResolveResult result;
				result.record = rec;
				result.bytes = bytes;
				result.source = "system";
				return result;
			}
			return finish("system", rec, withBytes);
		}
		auto hop = (!direct && intermediary.length) ? "intermediary" : "authority";
		rec = fetchRecord(key, hop);
		user.putRecord(key, rec);
		return finish(hop, rec, withBytes);
	}

	private ubyte[] pinBytes(Record rec) {
		if (!user.hasBlob(rec.hashHex)) {
			throw new NotFoundException(
				"The pin does not have blob " ~ rec.hashHex ~ " in the user store. Next: put the file, then pin it. Pins are not downloaded.");
		}
		return user.getBlob(rec.hashHex);
	}

	private ResolveResult finish(string source, Record rec, bool withBytes) {
		ResolveResult result;
		result.record = rec;
		result.source = source;
		if (withBytes) result.bytes = ensureBlob(rec);
		return result;
	}

	private ubyte[] ensureBlob(Record rec) {
		if (rec.scopeName == "pin") return pinBytes(rec);
		if (user.hasBlob(rec.hashHex)) return user.getBlob(rec.hashHex);
		if (system !is null && system.hasBlob(rec.hashHex)) {
			auto bytes = system.getBlob(rec.hashHex);
			user.publishBytes(rec.hashHex, bytes);
			return bytes;
		}
		string base;
		string[string] headers;
		if (!direct && intermediary.length) {
			base = intermediary;
			headers[headerAuthority] = rec.authority;
		} else {
			base = cacheBaseFromAuthority(rec.authority);
			if (base.length == 0) base = publisherBase(rec.provider);
		}
		auto res = httpExchange("GET", joinUrl(base, "/v1/blobs/" ~ rec.hashHex), null, headers);
		if (res.status != 200) {
			throw new CacheException(
				"Could not fetch blob " ~ rec.hashHex ~ " (" ~ res.status.to!string ~ "). Next: check the authority URL " ~ rec.authority ~ ".",
				4);
		}
		user.publishBytes(rec.hashHex, res.body);
		return res.body.dup;
	}

	private Record fetchRecord(CacheKey key, string hop) {
		auto base = hop == "intermediary" ? intermediary : publisherBase(key.provider);
		auto res = httpExchange("GET", joinUrl(base, "/v1/records/" ~ key.toPath()), null, null);
		if (res.status == 404) {
			throw new NotFoundException(
				"No record for " ~ key.toDisplay() ~ ". Next: put the record, or check the publisher.");
		}
		if (res.status != 200) {
			auto detail = cast(string) res.body;
			if (detail.length > 240) detail = detail[0 .. 240];
			throw new CacheException(
				"Record fetch returned " ~ res.status.to!string ~ " for " ~ key.toDisplay() ~ ". " ~ detail ~ " Next: retry, or pass --direct to skip the intermediary.",
				4);
		}
		auto rec = recordFromJson(cast(string) res.body);
		if (rec.authority.length == 0) {
			throw new IntegrityException(
				"The record has no authority URL. Next: the publisher must set one. This client will not invent it.");
		}
		if (rec.provider.length && rec.provider != key.provider) {
			throw new IntegrityException(
				"The record names provider " ~ rec.provider ~ " but the key asked for " ~ key.provider ~ ". This client will not rewrite it.");
		}
		rec.scopeName = "provider";
		rec.provider = key.provider;
		rec.catalog = key.catalog;
		rec.name = key.name;
		rec.ver = key.ver;
		rec.role = key.role;
		return rec;
	}

	private string publisherBase(string provider) {
		if (auto p = provider in publishers) return *p;
		return "https://" ~ provider ~ "/.well-known/asset-cache";
	}
}
