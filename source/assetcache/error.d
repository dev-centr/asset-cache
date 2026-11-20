module assetcache.error;

class CacheException : Exception {
	int code;
	this(string msg, int code = 1, string file = __FILE__, size_t line = __LINE__) {
		this.code = code;
		super(msg, file, line);
	}
}

class UsageException : CacheException {
	this(string msg, string file = __FILE__, size_t line = __LINE__) {
		super(msg, 2, file, line);
	}
}

class NotFoundException : CacheException {
	this(string msg, string file = __FILE__, size_t line = __LINE__) {
		super(msg, 3, file, line);
	}
}

class IntegrityException : CacheException {
	this(string msg, string file = __FILE__, size_t line = __LINE__) {
		super(msg, 4, file, line);
	}
}
