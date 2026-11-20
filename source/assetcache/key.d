module assetcache.key;

import assetcache.error;

/// A provider key. The provider is a domain, not the calling app.
struct CacheKey {
	string provider;
	string catalog;
	string name;
	string ver;
	string role;

	string toPath() const {
		return provider ~ "/" ~ catalog ~ "/" ~ name ~ "/" ~ ver ~ "/" ~ role;
	}

	/// Human form: `devcentr.org / grammars / asciidoc / 1.2 / url`
	string toDisplay() const {
		return provider ~ " / " ~ catalog ~ " / " ~ name ~ " / " ~ ver ~ " / " ~ role;
	}
}

CacheKey keyFromParts(string provider, string catalog, string name, string ver, string role) {
	CacheKey k;
	k.provider = normalizeProvider(provider);
	k.catalog = requireToken(catalog, "catalog");
	k.name = requireToken(name, "name");
	k.ver = requireVersion(ver);
	k.role = requireToken(role, "role");
	return k;
}

string normalizeProvider(string raw) {
	import std.string : toLower;
	auto s = raw.toLower();
	if (s == "local") {
		throw new UsageException(
			"local is the private pin prefix, not a provider. Next: use the publisher domain, and pin with asset-cache pin.");
	}
	if (!providerOk(s)) {
		throw new UsageException(
			"The provider must be a domain such as devcentr.org. Next: use the site that publishes the asset, not the app name.");
	}
	return s;
}

string requireApp(string app) {
	if (!tokenOk(app, true)) {
		throw new UsageException(
			"The app id may contain letters, digits, dots, underscores, and hyphens. Next: pick a short id such as my-editor.");
	}
	return app;
}

private bool tokenOk(string s, bool allowUpper) {
	if (s.length == 0 || s.length > 200) return false;
	if (s == "." || s == "..") return false;
	foreach (c; s) {
		bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
		if (allowUpper && c >= 'A' && c <= 'Z') ok = true;
		if (!ok) return false;
	}
	return true;
}

private string requireToken(string s, string what) {
	import std.string : toLower;
	auto n = s.toLower();
	if (!tokenOk(n, false)) {
		throw new UsageException(
			"The " ~ what ~ " may contain lowercase letters, digits, dots, underscores, and hyphens. Next: rename that part of the key.");
	}
	return n;
}

private string requireVersion(string s) {
	if (s.length == 0 || s.length > 80 || s == "." || s == "..") {
		throw new UsageException("The version is empty or too long. Next: use a version such as 1.2.");
	}
	foreach (c; s) {
		bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
			|| c == '.' || c == '_' || c == '-' || c == '+';
		if (!ok) {
			throw new UsageException(
				"The version contains a character this cache does not accept. Next: use a version such as 1.2.");
		}
	}
	return s;
}

private bool providerOk(string s) {
	if (s.length < 3 || s.length > 253) return false;
	if (s[0] == '.' || s[$ - 1] == '.') return false;
	bool dot = false;
	foreach (c; s) {
		bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-';
		if (!ok) return false;
		if (c == '.') dot = true;
	}
	return dot;
}

unittest {
	auto k = keyFromParts("DevCentr.org", "grammars", "asciidoc", "1.2", "url");
	assert(k.provider == "devcentr.org");
	assert(k.toDisplay() == "devcentr.org / grammars / asciidoc / 1.2 / url");
	assert(k.toPath() == "devcentr.org/grammars/asciidoc/1.2/url");
}
