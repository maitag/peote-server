package peote.server;

import sys.io.File;

/**
	Config holder + reader — a port of `Peote/MaiConfig.pm`.

	Values are stored as strings (as in the Perl hash) with typed accessors on
	top. Reading a config file overlays recognised keys onto the defaults; each
	value is validated the same way the original did and rejected (with a printed
	message) when it does not match.
*/
class Config {
	// value kinds, mirroring MaiConfig's $config_struct
	static inline var NUMBER = "(NUMBER)";
	static inline var STRING = "(STRING)";
	static inline var IP = "(IP)";
	static inline var DOMAIN_IP = "(DOMAIN|IP)";

	// key -> either a kind above, or a set of allowed literal values
	static var struct:Map<String, Array<String>> = [
		"address" => [DOMAIN_IP],
		"port" => [NUMBER],
		"forward_http_address" => [DOMAIN_IP],
		"forward_http_port" => [NUMBER],
		"forward_https_address" => [DOMAIN_IP],
		"forward_https_port" => [NUMBER],
		"max_connections_per_ip" => [NUMBER],
		"compress_min_bytes" => [NUMBER],
		"compress_level" => [NUMBER],
		"logging" => ["on", "off"],
		"error_logging" => ["on", "off"],
		"access_logging" => ["on", "off"],
		"logfile" => [STRING],
		"error_logfile" => [STRING],
		"access_logfile" => [STRING]
	];

	var values:Map<String, String>;

	public function new() {
		values = [
			"address" => "localhost",
			"port" => "7680",
			"forward_http_address" => "localhost",
			"forward_http_port" => "80",
			"forward_https_address" => "localhost",
			"forward_https_port" => "443",
			"max_connections_per_ip" => "13",
			"compress_min_bytes" => "50",
			"compress_level" => "6",
			"logging" => "on",
			"error_logging" => "on",
			"access_logging" => "on",
			"logfile" => "peote.log",
			"error_logfile" => "",
			"access_logfile" => "",
			"debug" => "0"
		];
	}

	public inline function get(key:String):String {
		return values.exists(key) ? values.get(key) : "";
	}

	public inline function getInt(key:String):Int {
		var v = Std.parseInt(get(key));
		return v == null ? 0 : v;
	}

	public inline function getBool(key:String):Bool {
		return get(key) == "on";
	}

	public inline function get_debug():Bool {
		return getInt("debug") != 0;
	}

	static var reComment = ~/#.*/;
	static var reLead = ~/^\s+/;
	static var reTrail = ~/\s+$/;
	static var reNumber = ~/(\d+)/;
	static var reString = ~/['"]*([^'"]*)['"]*/;
	static var reIp = ~/(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})/;
	static var reDomainIp = ~/([\d\w\-\.]+)/;

	public static function read(fn:String):Config {
		var config = new Config();
		if (!sys.FileSystem.exists(fn)) return config;

		var content = File.getContent(fn);
		for (rawLine in content.split("\n")) {
			var line = reComment.replace(rawLine, ""); // strip comments
			line = reLead.replace(line, ""); // trim leading ws
			line = reTrail.replace(line, ""); // trim trailing ws
			if (line.length == 0) continue;

			var eq = ~/\s*=\s*/;
			if (!eq.match(line)) continue;
			var idx = eq.matchedPos();
			var vr = line.substr(0, idx.pos).toLowerCase();
			var wert = line.substr(idx.pos + idx.len).toLowerCase();

			if (!struct.exists(vr)) {
				Sys.println("Error in config, unknow param: '" + vr + "'");
				continue;
			}

			var kinds = struct.get(vr);
			if (kinds.length == 1 && (kinds[0] == NUMBER || kinds[0] == STRING || kinds[0] == IP || kinds[0] == DOMAIN_IP)) {
				switch (kinds[0]) {
					case NUMBER:
						if (reNumber.match(wert)) config.values.set(vr, reNumber.matched(1));
						else Sys.println("Error in config, value for '" + vr + "' is not a number!");
					case STRING:
						if (reString.match(wert)) config.values.set(vr, reString.matched(1));
						else Sys.println("Error in config, value for '" + vr + "' contains no string!");
					case IP:
						if (reIp.match(wert)) config.values.set(vr, reIp.matched(1));
						else Sys.println("Error in config, value for '" + vr + "' is not an IP Adress!");
					case DOMAIN_IP:
						if (reDomainIp.match(wert)) config.values.set(vr, reDomainIp.matched(1));
						else Sys.println("Error in config, value for '" + vr + "' (no valid domain or ip)");
				}
			} else {
				// a set of allowed literal values
				if (kinds.indexOf(wert) >= 0) config.values.set(vr, wert);
				else Sys.println("Error in config, possible values for '" + vr + "' = " + kinds.join(" | "));
			}
		}
		return config;
	}
}
