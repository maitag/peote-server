import peote.server.Config;
import peote.server.Logger;
import peote.server.Server;

/**
	Entry point — port of `peote-server.pl`.

	Reads the config file (default `peote-server.conf`, or the path given as the
	first argument), builds the logger and server, and runs the reactor.
*/
class Main {
	static function main() {
		var args = Sys.args();
		var configPath = (args.length > 0) ? args[0] : "peote-server.conf";

		var config = Config.read(configPath);
		var logger = new Logger(config);
		var server = new Server(config, logger);
		server.run();
	}
}
