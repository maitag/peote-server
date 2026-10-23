package peote.server;

import sys.io.File;

/**
	Logger — a port of `Peote/MaiLogger.pm`.

	Honours `logging` on/off, optional per-type (ACCESS/ERROR) log files and
	logging flags, and writes to a file or STDOUT. The timestamp format is kept
	identical to the original: "HH:MM YYYY/M/D" (only hours and minutes padded).
*/
class Logger {
	var config:Config;

	public function new(config:Config) {
		this.config = config;
	}

	public function log(msg:String, ?typ:String):Void {
		var logfile = config.get("logfile");

		if (config.get("logging") == "on") {
			if (typ != null) {
				if (typ == "ACCESS" && config.get("access_logging") == "on") {
					msg = getTime() + " ACCESS:\t" + msg;
					if (config.get("access_logfile") != "") logfile = config.get("access_logfile");
				} else if (typ == "ERROR" && config.get("error_logging") == "on") {
					msg = getTime() + " ERROR :\t" + msg;
					if (config.get("error_logfile") != "") logfile = config.get("error_logfile");
				} else {
					msg = getTime() + " " + typ + ":\t" + msg;
				}
			}

			var line = getTime() + "  " + msg;
			if (logfile != "") {
				try {
					var out = File.append(logfile, false);
					out.writeString(line);
					out.close();
				} catch (e:Dynamic) {
					// mirror the Perl: a failed open is silently ignored
				}
			} else {
				Sys.print(line);
			}
		}
	}

	public function getTime():String {
		var now = Date.now();
		var h = now.getHours();
		var min = now.getMinutes();
		var tag = now.getDate();
		var monat = now.getMonth() + 1;
		var jahr = now.getFullYear();
		var hs = (h < 10) ? "0" + h : "" + h;
		var mins = (min < 10) ? "0" + min : "" + min;
		return hs + ":" + mins + " " + jahr + "/" + monat + "/" + tag;
	}
}
