module assetcache.protocol;

/// Protocol id carried on identity responses and `X-Asset-Cache-Protocol`.
enum string protocolId = "devcentr.org/asset-cache/v1";

/// Response role when this process is only storing a copy.
enum string roleCache = "cache";

/// Response role when the provider is a namespace this process publishes.
enum string roleAuthority = "authority";

enum string headerRole = "X-Asset-Cache-Role";
enum string headerAuthority = "X-Asset-Cache-Authority";
enum string headerProtocol = "X-Asset-Cache-Protocol";

/**
 * Returned by `GET /v1/identity`.
 *
 * The publisher named by a record's authority URL is the source.
 * This process may store a copy and serve it. It must not rewrite a
 * provider namespace as if it had published that namespace.
 * A client may skip the intermediary and request the publisher directly.
 * A Nix binary cache is the place clients treat as the source. This is not that.
 */
enum string identityNote =
	"This process is a cache unless the provider is one it publishes. " ~
	"The publisher at the record authority URL is the authority. " ~
	"A client may skip this process and use that publisher. " ~
	"This is not a Nix binary cache: the cache is not the source.";

/// JSON `schema` field on a stored record.
enum string recordSchema = "devcentr.org/asset-cache/record/v1";
