<?php
// Users, their passwords, and AUTH.

final class AclUser
{
    public bool $noPassword = false;
    /** @var string[] SHA-256 hex digests */
    public array $passwordHashes = [];
}

final class Acl
{
    /** @var array<string, AclUser> */
    private array $users = [];

    public function __construct()
    {
        // Out of the box the default user needs no password, so everyone gets in.
        $default = new AclUser();
        $default->noPassword = true;
        $this->users['default'] = $default;
    }

    /** Whether a brand new connection starts out logged in. */
    public function passwordlessLogin(): bool
    {
        return $this->users['default']->noPassword;
    }

    public function register(array &$handlers): void
    {
        $handlers['ACL'] = $this->aclCommand(...);
        $handlers['AUTH'] = $this->auth(...);
    }

    private function aclCommand(Client $client, array $args): string
    {
        $sub = Args::get($args, 1);
        switch (strtoupper($sub)) {
            case 'WHOAMI':
                return Resp::bulk($client->username);
            case 'GETUSER':
                return $this->describe(Args::get($args, 2));
            case 'SETUSER':
                $name = Args::get($args, 2);
                if (!isset($this->users[$name])) {
                    $this->users[$name] = new AclUser();
                }
                $user = $this->users[$name];
                foreach (array_slice($args, 3) as $rule) {
                    self::apply($user, $rule);
                }
                return Resp::OK;
            default:
                throw new CommandError("ERR unknown subcommand '{$sub}'");
        }
    }

    private function describe(string $name): string
    {
        $user = $this->users[$name] ?? null;
        if ($user === null) {
            return Resp::NULL_BULK;
        }
        return Resp::arrayOf([
            Resp::bulk('flags'), Resp::bulkArray($user->noPassword ? ['nopass'] : []),
            Resp::bulk('passwords'), Resp::bulkArray($user->passwordHashes),
        ]);
    }

    private static function apply(AclUser $user, string $rule): void
    {
        if (str_starts_with($rule, '>')) {
            $user->passwordHashes[] = self::sha256(substr($rule, 1));
            $user->noPassword = false;
        } elseif (str_starts_with($rule, '<')) {
            $at = array_search(self::sha256(substr($rule, 1)), $user->passwordHashes, true);
            if ($at !== false) {
                array_splice($user->passwordHashes, $at, 1);
            }
        } elseif (strcasecmp($rule, 'nopass') === 0) {
            $user->noPassword = true;
            $user->passwordHashes = [];
        } elseif (strcasecmp($rule, 'resetpass') === 0) {
            $user->noPassword = false;
            $user->passwordHashes = [];
        } elseif (strcasecmp($rule, 'on') !== 0 && strcasecmp($rule, 'off') !== 0) {
            throw new CommandError("ERR Error in ACL SETUSER modifier '{$rule}': Syntax error");
        }
    }

    /** AUTH password, or AUTH username password. */
    private function auth(Client $client, array $args): string
    {
        if (count($args) < 2) {
            throw new WrongArgs();
        }
        $name = count($args) > 2 ? $args[1] : 'default';
        $password = $args[count($args) - 1];

        $user = $this->users[$name] ?? null;
        if ($user === null || !($user->noPassword || in_array(self::sha256($password), $user->passwordHashes, true))) {
            return Resp::error('WRONGPASS invalid username-password pair or user is disabled.');
        }
        $client->authenticated = true;
        $client->username = $name;
        return Resp::OK;
    }

    // Like Redis, we only ever keep the hash of a password, never the password itself.
    private static function sha256(string $text): string
    {
        return hash('sha256', $text);
    }
}
