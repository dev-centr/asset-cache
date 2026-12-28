module assetcache.lock_;

import std.path : buildPath, dirName;
import std.utf : toUTF16z;

import assetcache.error;

version (Windows) {
	import core.sys.windows.windows : CloseHandle, CreateFileW, FILE_ATTRIBUTE_NORMAL,
		GENERIC_READ, GENERIC_WRITE, GetLastError, INVALID_HANDLE_VALUE, OPEN_ALWAYS;

	extern (Windows) int MoveFileExW(const(wchar)* existing, const(wchar)* newName, uint flags) nothrow @nogc;

	enum uint moveReplaceExisting = 1;
	enum uint moveWriteThrough = 8;
	enum uint errorSharingViolation = 32;
}

/// Exclusive lock file. Hold it only while publishing one hash or one record.
final class ExclusiveLock {
	private bool held;

	version (Windows) {
		import core.sys.windows.windows : HANDLE;
		private HANDLE handle = INVALID_HANDLE_VALUE;
	} else {
		private int fd = -1;
	}

	static ExclusiveLock acquire(string path) {
		import core.thread : Thread;
		import core.time : dur;
		import std.file : mkdirRecurse;

		mkdirRecurse(dirName(path));
		auto lk = new ExclusiveLock();
		foreach (i; 0 .. 400) {
			version (Windows) {
				auto h = CreateFileW(path.toUTF16z, GENERIC_READ | GENERIC_WRITE,
					0, null, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
				if (h != INVALID_HANDLE_VALUE) {
					lk.handle = h;
					lk.held = true;
					return lk;
				}
				if (GetLastError() != errorSharingViolation) {
					throw new CacheException(
						"Could not open the lock file " ~ path ~ ". Next: check that the store directory is writable.",
						1);
				}
			} else {
				import core.sys.posix.fcntl : O_CREAT, O_RDWR, open;
				import core.sys.posix.unistd : close;
				import std.string : toStringz;

				enum int LOCK_EX = 2;
				enum int LOCK_NB = 4;
				extern (C) int flock(int fd, int operation) nothrow @nogc;

				auto fd = open(path.toStringz, O_RDWR | O_CREAT, 420);
				if (fd >= 0) {
					if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
						lk.fd = fd;
						lk.held = true;
						return lk;
					}
					close(fd);
				}
			}
			Thread.sleep(dur!"msecs"(10));
		}
		throw new CacheException(
			"Could not lock " ~ path ~ " after waiting. Next: retry the command.", 1);
	}

	void release() {
		if (!held) return;
		held = false;
		version (Windows) {
			CloseHandle(handle);
			handle = INVALID_HANDLE_VALUE;
		} else {
			import core.sys.posix.unistd : close;

			enum int LOCK_UN = 8;
			extern (C) int flock(int fd, int operation) nothrow @nogc;

			flock(fd, LOCK_UN);
			close(fd);
			fd = -1;
		}
	}

	~this() {
		release();
	}
}

void moveIntoPlace(string from, string dest, bool replace) {
	import std.conv : to;
	import std.file : exists, mkdirRecurse, remove, rename;

	mkdirRecurse(dirName(dest));
	version (Windows) {
		if (!replace && exists(dest)) {
			remove(from);
			return;
		}
		uint flags = moveWriteThrough;
		if (replace) flags |= moveReplaceExisting;
		if (!MoveFileExW(from.toUTF16z, dest.toUTF16z, flags)) {
			if (!replace && exists(dest)) {
				remove(from);
				return;
			}
			throw new CacheException(
				"Could not publish " ~ dest ~ " (Windows error " ~ to!string(GetLastError()) ~ "). Next: retry.",
				1);
		}
	} else {
		if (!replace && exists(dest)) {
			remove(from);
			return;
		}
		if (replace && exists(dest)) remove(dest);
		rename(from, dest);
	}
}
