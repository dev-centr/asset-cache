# asset-cache

Shared pull-through cache: one blob pool, provider records, and `local/<app>` pins.

* Protocol and store: `source/assetcache/`
* Command: `source/cli/main.d` and `help/help.kdl`
* Example grammar role: `examples/grammars/asciidoc/1.2/url`
* Docs: `docs/modules/ROOT/pages/`

Do not add a second store, schema, or daemon for a catalog. The publisher in `authority` stays the source. The HTTP service is a cache except for domains it publishes.
