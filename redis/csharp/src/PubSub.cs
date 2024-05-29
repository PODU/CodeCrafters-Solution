using System.Security.Cryptography;

namespace CodecraftersRedis;

public sealed class PubSub
{
    private readonly Dictionary<string, List<Client>> _subscribers = new();

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["SUBSCRIBE"] = Subscribe;
        handlers["UNSUBSCRIBE"] = Unsubscribe;
        handlers["PUBLISH"] = Publish;
    }

    /// <summary>One confirmation per channel, all sent back together.</summary>
    private byte[] Subscribe(Client client, List<string> args)
    {
        var channels = args.Skip(1).ToList();
        if (channels.Count == 0)
        {
            throw new WrongArity();
        }
        var confirmations = new List<byte[]>();
        foreach (string channel in channels)
        {
            if (!client.Channels.Contains(channel))
            {
                client.Channels.Add(channel);
            }
            if (!_subscribers.TryGetValue(channel, out var listeners))
            {
                listeners = new List<Client>();
                _subscribers[channel] = listeners;
            }
            if (!listeners.Contains(client))
            {
                listeners.Add(client);
            }
            confirmations.Add(Confirmation("subscribe", channel, client));
        }
        return Resp.Concat(confirmations);
    }

    private byte[] Unsubscribe(Client client, List<string> args)
    {
        // With no channels named, it means every channel we're in.
        var channels = args.Count > 1 ? args.Skip(1).ToList() : client.Channels.ToList();
        if (channels.Count == 0)
        {
            return Resp.Array(new[] { Resp.Bulk("unsubscribe"), Resp.NullBulk, Resp.Integer(0) });
        }
        var confirmations = new List<byte[]>();
        foreach (string channel in channels)
        {
            Leave(client, channel);
            confirmations.Add(Confirmation("unsubscribe", channel, client));
        }
        return Resp.Concat(confirmations);
    }

    private byte[] Publish(Client client, List<string> args)
    {
        string channel = args[1];
        var listeners = _subscribers.TryGetValue(channel, out var found) ? found.ToList() : new List<Client>();
        byte[] message = Resp.BulkArray(new[] { "message", channel, args[2] });
        foreach (var listener in listeners)
        {
            listener.Send(message);
        }
        return Resp.Integer(listeners.Count);
    }

    public void UnsubscribeAll(Client client)
    {
        foreach (string channel in client.Channels.ToList())
        {
            Leave(client, channel);
        }
    }

    private void Leave(Client client, string channel)
    {
        client.Channels.Remove(channel);
        if (_subscribers.TryGetValue(channel, out var listeners))
        {
            listeners.Remove(client);
            if (listeners.Count == 0)
            {
                _subscribers.Remove(channel);
            }
        }
    }

    private static byte[] Confirmation(string kind, string channel, Client client) =>
        Resp.Array(new[] { Resp.Bulk(kind), Resp.Bulk(channel), Resp.Integer(client.Channels.Count) });
}

/// <summary>Users, their passwords, and AUTH.</summary>
public sealed class Acl
{
    private sealed class User
    {
        // volatile because new connections read it without taking the database lock
        public volatile bool NoPassword;
        public readonly List<string> PasswordHashes = new();
    }

    private readonly Dictionary<string, User> _users = new();

    public Acl()
    {
        // Out of the box the default user needs no password, so everyone gets in.
        _users["default"] = new User { NoPassword = true };
    }

    /// <summary>Whether a brand new connection starts out logged in.</summary>
    public bool PasswordlessLogin() => _users["default"].NoPassword;

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["ACL"] = AclCommand;
        handlers["AUTH"] = Auth;
    }

    private byte[] AclCommand(Client client, List<string> args)
    {
        switch (args[1].ToUpperInvariant())
        {
            case "WHOAMI":
                return Resp.Bulk(client.Username);
            case "GETUSER":
                return Describe(args[2]);
            case "SETUSER":
                if (!_users.TryGetValue(args[2], out var user))
                {
                    user = new User();
                    _users[args[2]] = user;
                }
                foreach (string rule in args.Skip(3))
                {
                    ApplyRule(user, rule);
                }
                return Resp.Ok;
            default:
                throw new CommandError($"ERR unknown subcommand '{args[1]}'");
        }
    }

    private byte[] Describe(string name)
    {
        if (!_users.TryGetValue(name, out var user))
        {
            return Resp.NullBulk;
        }
        return Resp.Array(new[]
        {
            Resp.Bulk("flags"), Resp.BulkArray(user.NoPassword ? new[] { "nopass" } : System.Array.Empty<string>()),
            Resp.Bulk("passwords"), Resp.BulkArray(user.PasswordHashes),
        });
    }

    private static void ApplyRule(User user, string rule)
    {
        if (rule.StartsWith('>'))
        {
            user.PasswordHashes.Add(Sha256(rule.Substring(1)));
            user.NoPassword = false;
        }
        else if (rule.StartsWith('<'))
        {
            user.PasswordHashes.Remove(Sha256(rule.Substring(1)));
        }
        else if (rule.Equals("nopass", StringComparison.OrdinalIgnoreCase))
        {
            user.NoPassword = true;
            user.PasswordHashes.Clear();
        }
        else if (rule.Equals("resetpass", StringComparison.OrdinalIgnoreCase))
        {
            user.NoPassword = false;
            user.PasswordHashes.Clear();
        }
        else if (!rule.Equals("on", StringComparison.OrdinalIgnoreCase) && !rule.Equals("off", StringComparison.OrdinalIgnoreCase))
        {
            throw new CommandError($"ERR Error in ACL SETUSER modifier '{rule}': Syntax error");
        }
    }

    /// <summary>AUTH password, or AUTH username password.</summary>
    private byte[] Auth(Client client, List<string> args)
    {
        if (args.Count < 2)
        {
            throw new WrongArity();
        }
        string name = args.Count > 2 ? args[1] : "default";
        string password = args[^1];

        if (!_users.TryGetValue(name, out var user) || !(user.NoPassword || user.PasswordHashes.Contains(Sha256(password))))
        {
            return Resp.Error("WRONGPASS invalid username-password pair or user is disabled.");
        }
        client.Authenticated = true;
        client.Username = name;
        return Resp.Ok;
    }

    // Like Redis, we only ever keep the hash of a password, never the password itself.
    private static string Sha256(string text) => Convert.ToHexString(SHA256.HashData(Resp.Bytes(text))).ToLowerInvariant();
}
