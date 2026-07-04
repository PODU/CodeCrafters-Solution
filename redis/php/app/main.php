<?php
// A Redis server: run as `php app/main.php --port 6379 [...]`.

error_reporting(E_ALL);
ini_set('display_errors', 'stderr');

require_once __DIR__ . '/Errors.php';
require_once __DIR__ . '/Resp.php';
require_once __DIR__ . '/Numbers.php';
require_once __DIR__ . '/Config.php';
require_once __DIR__ . '/Database.php';
require_once __DIR__ . '/SortedSet.php';
require_once __DIR__ . '/Client.php';
require_once __DIR__ . '/Block.php';
require_once __DIR__ . '/Rdb.php';
require_once __DIR__ . '/Aof.php';
require_once __DIR__ . '/Replication.php';
require_once __DIR__ . '/ReplicaLink.php';
require_once __DIR__ . '/commands/ServerCommands.php';
require_once __DIR__ . '/commands/StringCommands.php';
require_once __DIR__ . '/commands/BitmapCommands.php';
require_once __DIR__ . '/commands/ListCommands.php';
require_once __DIR__ . '/commands/StreamCommands.php';
require_once __DIR__ . '/commands/SortedSetCommands.php';
require_once __DIR__ . '/commands/GeoCommands.php';
require_once __DIR__ . '/commands/PubSub.php';
require_once __DIR__ . '/commands/Acl.php';
require_once __DIR__ . '/Commands.php';
require_once __DIR__ . '/Server.php';

$config = Config::fromArgs(array_slice($argv, 1));
$commands = new Commands(new Database(), $config);
$commands->restorePersistedData();
(new Server($config, $commands))->run();
