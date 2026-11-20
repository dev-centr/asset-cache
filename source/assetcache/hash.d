module assetcache.hash;

import std.algorithm : startsWith;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;

import assetcache.error;

string sha256Hex(const(ubyte)[] bytes) {
	auto dig = sha256Of(bytes);
	return toHexString!(LetterCase.lower)(dig).idup;
}

string normalizeHash(string raw) {
	import std.string : toLower;
	auto s = raw;
	if (s.startsWith("sha256:")) s = s[7 .. $];
	s = s.toLower();
	if (s.length != 64) {
		throw new UsageException(
			"The hash must be 64 hex characters, optionally prefixed with sha256:. Next: pass the hash the record stores.");
	}
	foreach (c; s) {
		bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
		if (!hex) {
			throw new UsageException(
				"The hash contains a non-hex character. Next: use the sha256 value from the record.");
		}
	}
	return s;
}

unittest {
	auto h = sha256Hex(cast(const(ubyte)[]) "abc");
	assert(h.length == 64);
	assert(normalizeHash("sha256:" ~ h) == h);
	assert(normalizeHash(h) == h);
}
