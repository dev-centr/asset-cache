module assetcache.store;

import std.file : dirEntries, exists, isFile, mkdirRecurse, read, remove, SpanMode, write;
import std.json : JSONValue;
import std.path : buildPath;

import assetcache.error;
import assetcache.hash;
import assetcache.key;
import assetcache.lock_;
import assetcache.record;

/// User or system store. Blobs are keyed only by hash. Records are keyed by provider.
final class Store {
	string root;
	bool readOnly;

	static Store open(string root, bool readOnly = false) {
		auto s = new Store();
		s.root = root;
		s.readOnly = readOnly;
		if (!readOnly) {
			mkdirRecurse(buildPath(root, "blobs"));
			mkdirRecurse(buildPath(root, "tmp"));
			mkdirRecurse(buildPath(root, "records"));
			mkdirRecurse(buildPath(root, "locks", "blobs"));
			mkdirRecurse(buildPath(root, "locks", "records"));
		}
		return s;
	}

	/// Opens a system layer. Missing directories are an empty read-only store, not an error.
	static Store openSystem(string root) {
		auto s = new Store();
		s.root = root;
		s.readOnly = true;
		return s;
	}

	string putBlob(const(void)[] bytes) {
		auto data = cast(const(ubyte)[]) bytes;
		return publishBytes(sha256Hex(data), data);
	}

	/// Publish bytes under their hash. A second publisher of the same hash keeps the first file.
	string publishBytes(string hash, const(ubyte)[] bytes) {
		enforceWritable();
		hash = normalizeHash(hash);
		auto got = sha256Hex(bytes);
		if (got != hash) {
			throw new IntegrityException(
				"Those bytes are not hash " ~ hash ~ ". Next: do not store them. The publisher bytes must match the record.");
		}
		auto dest = blobPath(hash);
		if (exists(dest)) return hash;
		auto temp = writeTemp(hash, bytes);
		auto lk = acquireBlobLock(hash);
		scope (exit) lk.release();
		if (exists(dest)) {
			if (exists(temp)) remove(temp);
			return hash;
		}
		moveIntoPlace(temp, dest, false);
		return hash;
	}

	bool hasBlob(string hash) {
		hash = normalizeHash(hash);
		return exists(blobPath(hash));
	}

	/// Readers of a finished blob take no lock.
	ubyte[] getBlob(string hash) {
		hash = normalizeHash(hash);
		auto path = blobPath(hash);
		if (!exists(path)) {
			throw new NotFoundException(
				"No blob " ~ hash ~ " is in this store. Next: resolve the record so the cache can fetch it.");
		}
		return cast(ubyte[]) read(path);
	}

	package ExclusiveLock acquireBlobLock(string hash) {
		hash = normalizeHash(hash);
		return ExclusiveLock.acquire(blobLockPath(hash));
	}

	package ExclusiveLock acquireRecordLock(CacheKey key) {
		return ExclusiveLock.acquire(recordLockPath(key));
	}

	void putRecord(CacheKey key, Record rec) {
		enforceWritable();
		if (rec.scopeName == "pin") {
			throw new UsageException("That record is a pin. Next: use pin, which writes under local/<app>.");
		}
		rec.scopeName = "provider";
		bindKey(key, rec);
		writeJson(recordPath(key), recordLockPath(key), rec);
	}

	bool tryGetRecord(CacheKey key, out Record rec) {
		return readJson(recordPath(key), rec);
	}

	void pin(string app, CacheKey key, const(void)[] bytes, string mediaType, JSONValue metadata, string authority) {
		enforceWritable();
		app = requireApp(app);
		auto hash = putBlob(bytes);
		if (authority.length == 0) authority = "local";
		auto rec = makeRecord(key, hash, authority, mediaType, metadata, "pin");
		writeJson(pinPath(app, key), pinLockPath(app, key), rec);
	}

	bool tryGetPin(string app, CacheKey key, out Record rec) {
		app = requireApp(app);
		if (!readJson(pinPath(app, key), rec)) return false;
		if (rec.scopeName != "pin") {
			throw new CacheException(
				"The file under local/" ~ app ~ " is not a pin. Next: pin the key again.", 4);
		}
		return true;
	}

	int blobCount() {
		return countFiles(buildPath(root, "blobs"));
	}

	bool storeLockExists() {
		return exists(buildPath(root, "locks", "store.lock"));
	}

	private void writeJson(string dest, string lockPath, Record rec) {
		import std.uuid : randomUUID;

		requireAuthority(rec);
		mkdirRecurse(buildPath(root, "tmp"));
		auto temp = buildPath(root, "tmp", "rec-" ~ randomUUID.toString() ~ ".json");
		write(temp, recordToJson(rec));
		auto lk = ExclusiveLock.acquire(lockPath);
		scope (exit) lk.release();
		moveIntoPlace(temp, dest, true);
	}

	private bool readJson(string path, out Record rec) {
		if (!exists(path)) return false;
		import std.file : readText;

		rec = recordFromJson(readText(path));
		return true;
	}

	private void bindKey(CacheKey key, ref Record rec) {
		if (rec.provider.length && rec.provider != key.provider) {
			throw new UsageException(
				"The record provider does not match the key. Next: keep the publisher domain. The cache will not rewrite it.");
		}
		rec.provider = key.provider;
		rec.catalog = key.catalog;
		rec.name = key.name;
		rec.ver = key.ver;
		rec.role = key.role;
	}

	private string writeTemp(string hash, const(ubyte)[] bytes) {
		import std.uuid : randomUUID;

		mkdirRecurse(buildPath(root, "tmp"));
		auto path = buildPath(root, "tmp", hash ~ "." ~ randomUUID.toString());
		write(path, bytes);
		return path;
	}

	private string blobPath(string hash) {
		return buildPath(root, "blobs", hash);
	}

	private string blobLockPath(string hash) {
		return buildPath(root, "locks", "blobs", hash ~ ".lock");
	}

	private string recordPath(CacheKey key) {
		return buildPath(root, "records", key.provider, key.catalog, key.name, key.ver, key.role ~ ".json");
	}

	private string recordLockPath(CacheKey key) {
		return buildPath(root, "locks", "records", key.provider, key.catalog, key.name, key.ver, key.role ~ ".lock");
	}

	private string pinPath(string app, CacheKey key) {
		return buildPath(root, "records", "local", app, key.provider, key.catalog, key.name, key.ver, key.role ~ ".json");
	}

	private string pinLockPath(string app, CacheKey key) {
		return buildPath(root, "locks", "records", "local", app, key.provider, key.catalog, key.name, key.ver, key.role ~ ".lock");
	}

	private void enforceWritable() {
		if (readOnly) {
			throw new UsageException(
				"This store is the system layer. It is read-only. Next: put into the user store.");
		}
	}
}

private int countFiles(string dir) {
	if (!exists(dir)) return 0;
	int n;
	foreach (e; dirEntries(dir, SpanMode.shallow, false)) {
		if (e.isFile) n++;
	}
	return n;
}

import std.json : JSONValue;
