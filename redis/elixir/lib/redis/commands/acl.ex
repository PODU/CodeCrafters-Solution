defmodule Redis.Commands.Acl do
  @moduledoc """
  Users, their passwords, and AUTH. Like Redis, we only ever keep the SHA-256
  of a password, never the password itself.
  """

  alias Redis.{Args, Commands, Resp, Text}

  def acl(state, pid, args) do
    subcommand = Args.at(args, 1)

    case Text.upcase(subcommand) do
      "WHOAMI" ->
        {:reply, Resp.bulk(Commands.client(state, pid).username), state}

      "GETUSER" ->
        {:reply, describe(Map.get(state.users, Args.at(args, 2))), state}

      "SETUSER" ->
        name = Args.at(args, 2)
        user = Map.get(state.users, name, %{nopass: false, passwords: []})
        user = args |> Enum.drop(3) |> Enum.reduce(user, &apply_rule/2)
        {:reply, Resp.ok(), %{state | users: Map.put(state.users, name, user)}}

      _ ->
        Args.error!("ERR unknown subcommand '" <> subcommand <> "'")
    end
  end

  @doc "Whether a brand new connection starts out logged in."
  def passwordless_login?(state), do: state.users["default"].nopass

  defp describe(nil), do: Resp.null_bulk()

  defp describe(user) do
    Resp.array([
      Resp.bulk("flags"),
      Resp.bulk_array(if(user.nopass, do: ["nopass"], else: [])),
      Resp.bulk("passwords"),
      Resp.bulk_array(user.passwords)
    ])
  end

  defp apply_rule(">" <> password, user),
    do: %{user | passwords: user.passwords ++ [sha256(password)], nopass: false}

  defp apply_rule("<" <> password, user),
    do: %{user | passwords: List.delete(user.passwords, sha256(password))}

  defp apply_rule(rule, user) do
    case Text.downcase(rule) do
      "nopass" -> %{user | nopass: true, passwords: []}
      "resetpass" -> %{user | nopass: false, passwords: []}
      "on" -> user
      "off" -> user
      _ -> Args.error!("ERR Error in ACL SETUSER modifier '" <> rule <> "': Syntax error")
    end
  end

  @doc "AUTH password, or AUTH username password."
  def auth(state, pid, args) do
    if length(args) < 2, do: raise(Redis.WrongArity)
    name = if length(args) > 2, do: Enum.at(args, 1), else: "default"
    password = List.last(args)

    case Map.get(state.users, name) do
      %{nopass: nopass, passwords: hashes} when nopass or hashes != [] ->
        if nopass or sha256(password) in hashes do
          client = Commands.client(state, pid)
          {:reply, Resp.ok(), Commands.put_client(state, pid, %{client | authenticated: true, username: name})}
        else
          wrong_password(state)
        end

      _ ->
        wrong_password(state)
    end
  end

  defp wrong_password(state),
    do: {:reply, Resp.error("WRONGPASS invalid username-password pair or user is disabled."), state}

  defp sha256(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
