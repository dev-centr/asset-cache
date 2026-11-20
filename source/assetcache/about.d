module assetcache.about;

enum string productVersion = "0.1.0";
enum string productBuild = "0.1.0+local";

string versionLine() {
	return "asset-cache " ~ productVersion ~ " (build " ~ productBuild ~ ")";
}
