module assetcache.http;

import std.algorithm : canFind, endsWith, startsWith;
import std.conv : to;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
import std.string : indexOf, join, lastIndexOf, split, strip, toLower;

import assetcache.error;
import assetcache.protocol;

struct HttpUrl {
	string scheme;
	string host;
	ushort port;
	string path;
}

struct HttpMessage {
	string method;
	string target;
	int status;
	string reason;
	string[string] headers;
	ubyte[] body;

	string header(string name) const {
		auto key = name.toLower();
		return (key in headers) ? headers[key] : "";
	}
}

HttpUrl parseHttpUrl(string url) {
	HttpUrl u;
	if (url.startsWith("https://")) {
		u.scheme = "https";
		url = url[8 .. $];
		u.port = 443;
	} else if (url.startsWith("http://")) {
		u.scheme = "http";
		url = url[7 .. $];
		u.port = 80;
	} else {
		throw new UsageException(
			"The URL must start with http:// or https://. Next: pass an absolute publisher or intermediary URL.");
	}
	auto slash = url.indexOf("/");
	string hostport = slash < 0 ? url : url[0 .. slash];
	u.path = slash < 0 ? "/" : url[slash .. $];
	if (hostport.length == 0) {
		throw new UsageException("The URL has no host. Next: include the publisher host.");
	}
	auto colon = hostport.lastIndexOf(":");
	if (colon > 0 && !hostport.canFind("]")) {
		u.host = hostport[0 .. colon];
		u.port = hostport[colon + 1 .. $].to!ushort;
	} else {
		u.host = hostport;
	}
	return u;
}

string joinUrl(string base, string path) {
	if (base.endsWith("/")) base = base[0 .. $ - 1];
	if (!path.startsWith("/")) path = "/" ~ path;
	return base ~ path;
}

/// Base of an asset-cache authority URL, before `/v1/records/`.
string cacheBaseFromAuthority(string authority) {
	auto marker = "/v1/records/";
	auto i = authority.indexOf(marker);
	if (i > 0) return authority[0 .. i];
	return "";
}

HttpMessage httpExchange(string method, string url, const(ubyte)[] body, string[string] extraHeaders) {
	auto parsed = parseHttpUrl(url);
	if (parsed.scheme == "https") return httpsExchange(method, parsed, body, extraHeaders);
	return httpSocketExchange(method, parsed, body, extraHeaders);
}

HttpMessage httpSocketExchange(string method, HttpUrl url, const(ubyte)[] body, string[string] extraHeaders) {
	import core.time : dur;

	TcpSocket socket;
	try {
		socket = new TcpSocket(new InternetAddress(url.host, url.port));
		socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"seconds"(10));
		socket.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"seconds"(10));
	} catch (Exception e) {
		throw new CacheException(
			"Could not reach " ~ url.host ~ ":" ~ url.port.to!string ~ ". Next: check the address. " ~ e.msg, 4);
	}
	scope (exit) socket.close();

	string[string] headers = extraHeaders.dup;
	headers["host"] = url.host ~ ":" ~ url.port.to!string;
	headers["connection"] = "close";
	headers["content-length"] = body.length.to!string;
	if ("content-type" !in headers) headers["content-type"] = "application/octet-stream";

	auto req = method ~ " " ~ url.path ~ " HTTP/1.1\r\n";
	foreach (name, value; headers) req ~= name ~ ": " ~ value ~ "\r\n";
	req ~= "\r\n";
	sendAll(socket, cast(ubyte[]) req);
	if (body.length) sendAll(socket, body);
	return readHttpResponse(socket);
}

private void sendAll(Socket socket, const(ubyte)[] data) {
	size_t sent;
	while (sent < data.length) {
		auto n = socket.send(data[sent .. $]);
		if (n <= 0) {
			throw new CacheException("The connection closed while sending. Next: retry.", 4);
		}
		sent += n;
	}
}

HttpMessage readHttpResponse(Socket socket) {
	auto msg = readHttpMessage(socket, false);
	return msg;
}

HttpMessage readHttpRequest(Socket socket) {
	return readHttpMessage(socket, true);
}

private HttpMessage readHttpMessage(Socket socket, bool request) {
	ubyte[] buf;
	while (true) {
		auto at = indexOfBytes(buf, cast(ubyte[]) "\r\n\r\n");
		if (at >= 0) {
			auto headerBytes = buf[0 .. at];
			auto rest = buf[at + 4 .. $];
			auto msg = parseHeaders(cast(string) headerBytes, request);
			auto length = contentLength(msg);
			if (rest.length > length) rest = rest[0 .. length];
			msg.body = rest.dup;
			while (msg.body.length < length) {
				ubyte[4096] chunk;
				auto n = socket.receive(chunk);
				if (n <= 0) {
					throw new CacheException(
						"The connection closed before the body finished. Next: retry.", 4);
				}
				auto need = length - msg.body.length;
				auto take = n < need ? n : need;
				msg.body ~= chunk[0 .. take];
			}
			return msg;
		}
		if (buf.length > 1024 * 1024) {
			throw new CacheException("The HTTP headers are too large. Next: check the peer.", 4);
		}
		ubyte[4096] chunk;
		auto n = socket.receive(chunk);
		if (n <= 0) {
			throw new CacheException("The connection closed before HTTP headers arrived. Next: retry.", 4);
		}
		buf ~= chunk[0 .. n];
	}
}

private HttpMessage parseHeaders(string text, bool request) {
	import std.string : lineSplitter;

	HttpMessage msg;
	bool first = true;
	foreach (line; lineSplitter(text)) {
		if (line.length == 0) continue;
		if (first) {
			first = false;
			auto parts = line.split(" ");
			if (request) {
				if (parts.length < 2) {
					throw new CacheException("The request line is not HTTP. Next: use HTTP/1.1.", 4);
				}
				msg.method = parts[0];
				msg.target = parts[1];
			} else {
				if (parts.length < 2) {
					throw new CacheException("The status line is not HTTP. Next: check the publisher.", 4);
				}
				msg.status = parts[1].to!int;
				msg.reason = parts.length > 2 ? parts[2 .. $].join(" ") : "";
			}
			continue;
		}
		auto colon = line.indexOf(":");
		if (colon < 1) continue;
		auto name = line[0 .. colon].strip.toLower();
		auto value = line[colon + 1 .. $].strip;
		msg.headers[name] = value;
	}
	return msg;
}

private size_t contentLength(HttpMessage msg) {
	auto raw = msg.header("content-length");
	if (raw.length == 0) return 0;
	auto n = raw.to!size_t;
	if (n > 32 * 1024 * 1024) {
		throw new CacheException("The body is larger than 32MB. Next: split the asset.", 4);
	}
	return n;
}

private ptrdiff_t indexOfBytes(const(ubyte)[] hay, const(ubyte)[] needle) {
	if (needle.length == 0 || hay.length < needle.length) return -1;
	foreach (i; 0 .. hay.length - needle.length + 1) {
		if (hay[i .. i + needle.length] == needle) return i;
	}
	return -1;
}

void writeHttpResponse(Socket socket, HttpMessage msg) {
	if (msg.reason.length == 0) msg.reason = reasonFor(msg.status);
	string head = "HTTP/1.1 " ~ msg.status.to!string ~ " " ~ msg.reason ~ "\r\n";
	bool sawLength = false;
	bool sawRole = false;
	foreach (name, value; msg.headers) {
		head ~= name ~ ": " ~ value ~ "\r\n";
		if (name.toLower() == "content-length") sawLength = true;
		if (name.toLower() == headerRole.toLower()) sawRole = true;
	}
	if (!sawLength) head ~= "Content-Length: " ~ msg.body.length.to!string ~ "\r\n";
	if (!sawRole) head ~= headerRole ~ ": " ~ roleCache ~ "\r\n";
	if (headerProtocol.toLower() !in msg.headers) head ~= headerProtocol ~ ": " ~ protocolId ~ "\r\n";
	head ~= "Connection: close\r\n\r\n";
	sendAll(socket, cast(ubyte[]) head);
	if (msg.body.length) sendAll(socket, msg.body);
}

string reasonFor(int status) {
	switch (status) {
	case 200:
		return "OK";
	case 400:
		return "Bad Request";
	case 404:
		return "Not Found";
	case 502:
		return "Bad Gateway";
	default:
		return "Error";
	}
}

HttpMessage textResponse(int status, string message, string role, string authority = "") {
	HttpMessage msg;
	msg.status = status;
	msg.reason = reasonFor(status);
	msg.body = cast(ubyte[]) message;
	msg.headers["content-type"] = "text/plain; charset=utf-8";
	msg.headers[headerRole.toLower()] = role;
	msg.headers[headerProtocol.toLower()] = protocolId;
	if (authority.length) msg.headers[headerAuthority.toLower()] = authority;
	return msg;
}

HttpMessage bytesResponse(int status, string contentType, const(ubyte)[] body, string role, string authority) {
	HttpMessage msg;
	msg.status = status;
	msg.reason = reasonFor(status);
	msg.body = body.dup;
	msg.headers["content-type"] = contentType;
	msg.headers[headerRole.toLower()] = role;
	msg.headers[headerProtocol.toLower()] = protocolId;
	if (authority.length) msg.headers[headerAuthority.toLower()] = authority;
	return msg;
}

private HttpMessage httpsExchange(string method, HttpUrl url, const(ubyte)[] body, string[string] extraHeaders) {
	version (Windows) {
		return winHttpExchange(method, url, body, extraHeaders);
	} else {
		throw new CacheException(
			"This build fetches HTTPS only on Windows. Next: use an http:// intermediary, or run the Windows build.",
			4);
	}
}

version (Windows) {
	private extern (Windows) {
		void* WinHttpOpen(const(wchar)*, uint, const(wchar)*, const(wchar)*, uint);
		void* WinHttpConnect(void*, const(wchar)*, ushort, uint);
		void* WinHttpOpenRequest(void*, const(wchar)*, const(wchar)*, const(wchar)*, const(wchar)*, const(wchar)**, uint);
		int WinHttpSendRequest(void*, const(wchar)*, uint, void*, uint, uint, size_t);
		int WinHttpReceiveResponse(void*, void*);
		int WinHttpReadData(void*, void*, uint, uint*);
		int WinHttpQueryHeaders(void*, uint, const(wchar)*, void*, uint*, uint*);
		int WinHttpCloseHandle(void*);
	}

	private enum uint accessDefault = 0;
	private enum uint flagSecure = 0x00800000;
	private enum uint queryStatus = 19;
	private enum uint queryFlagNumber = 0x20000000;
	private enum uint queryRawHeaders = 21;

	private HttpMessage winHttpExchange(string method, HttpUrl url, const(ubyte)[] body, string[string] extraHeaders) {
		import std.utf : toUTF16, toUTF16z, toUTF8;

		auto session = WinHttpOpen("asset-cache".toUTF16z, accessDefault, null, null, 0);
		if (session is null) {
			throw new CacheException("WinHTTP did not open. Next: retry the request.", 4);
		}
		scope (exit) WinHttpCloseHandle(session);
		auto connect = WinHttpConnect(session, url.host.toUTF16z, url.port, 0);
		if (connect is null) {
			throw new CacheException("WinHTTP could not connect to " ~ url.host ~ ". Next: check the publisher.", 4);
		}
		scope (exit) WinHttpCloseHandle(connect);
		uint flags = url.scheme == "https" ? flagSecure : 0;
		auto req = WinHttpOpenRequest(connect, method.toUTF16z, url.path.toUTF16z, null, null, null, flags);
		if (req is null) {
			throw new CacheException("WinHTTP could not open the request. Next: check the URL.", 4);
		}
		scope (exit) WinHttpCloseHandle(req);

		wstring headerBlock;
		foreach (name, value; extraHeaders) {
			headerBlock ~= toUTF16(name ~ ": " ~ value ~ "\r\n");
		}
		const(wchar)* headerPtr = headerBlock.length ? headerBlock.ptr : null;
		auto payload = body.length ? cast(void*) body.ptr : null;
		auto ok = WinHttpSendRequest(req, headerPtr, cast(uint) headerBlock.length, payload,
			cast(uint) body.length, cast(uint) body.length, 0);
		if (!ok || !WinHttpReceiveResponse(req, null)) {
			throw new CacheException("The HTTPS publisher did not answer. Next: retry, or use the recorded authority URL in a browser.", 4);
		}

		uint status;
		uint statusLen = uint.sizeof;
		uint headerIndex = 0;
		WinHttpQueryHeaders(req, queryStatus | queryFlagNumber, null, &status, &statusLen, &headerIndex);

		wchar[8192] raw;
		uint rawLen = cast(uint)(raw.length * wchar.sizeof);
		HttpMessage msg;
		msg.status = cast(int) status;
		uint rawIndex = 0;
		if (WinHttpQueryHeaders(req, queryRawHeaders, null, raw.ptr, &rawLen, &rawIndex)) {
			auto chars = rawLen / wchar.sizeof;
			auto text = toUTF8(raw[0 .. chars]);
			auto parsed = parseHeaders(text, false);
			msg.headers = parsed.headers;
		}
		ubyte[] acc;
		while (true) {
			ubyte[8192] chunk;
			uint got;
			if (!WinHttpReadData(req, chunk.ptr, chunk.length, &got) || got == 0) break;
			acc ~= chunk[0 .. got];
			if (acc.length > 32 * 1024 * 1024) {
				throw new CacheException("The body is larger than 32MB. Next: split the asset.", 4);
			}
		}
		msg.body = acc;
		return msg;
	}
}
