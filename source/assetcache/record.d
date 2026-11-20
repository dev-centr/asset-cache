module assetcache.record;

import std.json : JSONType, JSONValue, parseJSON;

import assetcache.error;
import assetcache.hash;
import assetcache.key;
import assetcache.protocol;

struct Record {
	string schema = recordSchema;
	string scopeName = "provider";
	string provider;
	string catalog;
	string name;
	string ver;
	string role;
	string hashHex;
	string authority;
	string mediaType = "application/octet-stream";
	JSONValue metadata;

	string hashPrefixed() const {
		return "sha256:" ~ hashHex;
	}

	CacheKey key() const {
		return keyFromParts(provider, catalog, name, ver, role);
	}
}

Record makeRecord(CacheKey key, string hashHex, string authority, string mediaType, JSONValue metadata, string scopeName) {
	Record r;
	r.provider = key.provider;
	r.catalog = key.catalog;
	r.name = key.name;
	r.ver = key.ver;
	r.role = key.role;
	r.hashHex = normalizeHash(hashHex);
	r.authority = authority;
	r.mediaType = mediaType.length ? mediaType : "application/octet-stream";
	r.scopeName = scopeName;
	r.metadata = metadata.type == JSONType.object ? metadata : parseJSON("{}");
	requireAuthority(r);
	return r;
}

void requireAuthority(const Record r) {
	if (r.authority.length == 0) {
		throw new UsageException(
			"A record needs an authority URL. Next: set the publisher URL. The cache will not invent one.");
	}
	if (r.scopeName != "provider" && r.scopeName != "pin") {
		throw new UsageException("scope must be provider or pin. Next: fix the record.");
	}
}

string recordToJson(const Record r) {
	JSONValue j = parseJSON("{}");
	j["schema"] = r.schema.length ? r.schema : recordSchema;
	j["scope"] = r.scopeName;
	j["provider"] = r.provider;
	j["catalog"] = r.catalog;
	j["name"] = r.name;
	j["version"] = r.ver;
	j["role"] = r.role;
	j["hash"] = "sha256:" ~ r.hashHex;
	j["authority"] = r.authority;
	j["mediaType"] = r.mediaType;
	j["metadata"] = r.metadata.type == JSONType.object ? r.metadata : parseJSON("{}");
	return j.toPrettyString() ~ "\n";
}

Record recordFromJson(string text) {
	JSONValue j;
	try {
		j = parseJSON(text);
	} catch (Exception e) {
		throw new CacheException(
			"The record is not JSON. Next: check the publisher response. " ~ e.msg, 4);
	}
	if (j.type != JSONType.object) {
		throw new CacheException("The record JSON must be an object. Next: check the publisher response.", 4);
	}
	Record r;
	r.schema = jsonString(j, "schema", recordSchema);
	r.scopeName = jsonString(j, "scope", "provider");
	r.provider = jsonString(j, "provider", "");
	r.catalog = jsonString(j, "catalog", "");
	r.name = jsonString(j, "name", "");
	r.ver = jsonString(j, "version", "");
	r.role = jsonString(j, "role", "");
	auto hashRaw = jsonString(j, "hash", "");
	r.authority = jsonString(j, "authority", "");
	r.mediaType = jsonString(j, "mediaType", "application/octet-stream");
	if (hashRaw.length == 0) {
		throw new CacheException("The record has no hash. Next: the publisher must name the blob hash.", 4);
	}
	r.hashHex = normalizeHash(hashRaw);
	if ("metadata" in j) {
		if (j["metadata"].type != JSONType.object) {
			throw new CacheException(
				"metadata must be a JSON object. Next: put spec links and other catalog fields there.", 4);
		}
		r.metadata = j["metadata"];
	} else {
		r.metadata = parseJSON("{}");
	}
	if (r.provider.length && r.catalog.length) {
		auto key = keyFromParts(r.provider, r.catalog, r.name, r.ver, r.role);
		r.provider = key.provider;
		r.catalog = key.catalog;
		r.name = key.name;
		r.ver = key.ver;
		r.role = key.role;
	}
	return r;
}

private string jsonString(JSONValue j, string field, string fallback) {
	if (field !in j || j[field].type == JSONType.null_) return fallback;
	if (j[field].type != JSONType.string) {
		throw new CacheException(
			"The record field " ~ field ~ " must be a string. Next: fix the publisher record.", 4);
	}
	return j[field].str;
}

unittest {
	auto key = keyFromParts("devcentr.org", "grammars", "asciidoc", "1.2", "url");
	JSONValue md = parseJSON(`{"spec":"https://docs.asciidoctor.org/asciidoc/latest/","note":"keep"}`);
	auto rec = makeRecord(key, sha256Hex(cast(const(ubyte)[]) "x"),
		"https://devcentr.org/.well-known/asset-cache/v1/records/grammars/asciidoc/1.2/url",
		"text/plain", md, "provider");
	auto again = recordFromJson(recordToJson(rec));
	assert(again.authority == rec.authority);
	assert(again.metadata["spec"].str == "https://docs.asciidoctor.org/asciidoc/latest/");
	assert(again.metadata["note"].str == "keep");
	assert(again.hashHex == rec.hashHex);
}
