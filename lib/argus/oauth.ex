defmodule Argus.OAuth do
  @moduledoc """
  Confidential OAuth clients, user grants, and opaque credentials for the agent API.
  Each approval creates an independent refresh family represented by its grant row.
  """

  import Ecto.Query
  require Logger

  alias Argus.Accounts.{Scope, User}
  alias Argus.OAuth.{Client, Grant, TokenPair}
  alias Argus.Repo

  @scopes ~w(errors:read errors:write)
  @code_lifetime 5 * 60
  @access_lifetime 60 * 60
  @refresh_lifetime 30 * 24 * 60 * 60
  @access_prefix "argus_oauth_access_"
  @dummy_secret_hash :crypto.hash(:sha256, "unregistered client")

  def scopes, do: @scopes

  def access_token?(@access_prefix <> encoded), do: byte_size(encoded) == 43
  def access_token?(_raw), do: false

  def parse_scopes(param, allowed \\ @scopes, default \\ ["errors:read"])
  def parse_scopes(param, _allowed, default) when param in [nil, ""], do: {:ok, default}

  def parse_scopes(param, allowed, _default) when is_binary(param) do
    scopes = String.split(param, " ")

    if Enum.all?(scopes, &(&1 in allowed)),
      do: {:ok, Enum.uniq(scopes)},
      else: {:error, :invalid_scope}
  end

  def parse_scopes(_param, _allowed, _default), do: {:error, :invalid_scope}

  def change_client, do: Client.changeset(%Client{}, %{})

  def create_client(%Scope{user: %User{role: :admin, id: id}}, attrs) do
    Repo.transact(fn ->
      case Repo.one(from u in User, where: u.id == ^id and u.role == :admin, lock: "FOR SHARE") do
        %User{} -> insert_client(attrs)
        nil -> {:error, :unauthorized}
      end
    end)
  end

  def create_client(_scope, _attrs), do: {:error, :unauthorized}

  defp insert_client(attrs) do
    secret = random("argus_oauth_secret_")
    client = %Client{client_id: random("argus_oauth_client_"), secret_hash: hash(secret)}

    with {:ok, client} <- client |> Client.changeset(attrs) |> Repo.insert() do
      {:ok, {client, secret}}
    end
  end

  def get_client("argus_oauth_client_" <> encoded = id) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, encoded), do: Repo.get_by(Client, client_id: id)
  end

  def get_client(_id), do: nil

  def authenticate_client(id, secret) when is_binary(id) and is_binary(secret) do
    client = get_client(id)
    expected = if client, do: client.secret_hash, else: @dummy_secret_hash

    if Plug.Crypto.secure_compare(hash(secret), expected) and client do
      {:ok, client}
    else
      {:error, :invalid_client}
    end
  end

  def authenticate_client(_id, _secret), do: {:error, :invalid_client}

  def approve(%Scope{user: %User{id: user_id}}, %Client{} = client, request) do
    code = random("argus_oauth_code_")

    grant =
      Repo.insert!(%Grant{
        user_id: user_id,
        client_id: client.id,
        scopes: request.scopes,
        redirect_uri: request.redirect_uri,
        code_challenge: request.code_challenge,
        code_hash: hash(code),
        expires_at: DateTime.add(now(), @code_lifetime)
      })

    audit(:grant_approved, grant)
    code
  end

  def exchange_code(%Client{id: client_id}, code, verifier, redirect_uri) do
    with true <- is_binary(code) and valid_verifier?(verifier) do
      code_hash = hash(code)
      challenge = verifier |> hash() |> Base.url_encode64(padding: false)

      Repo.transaction(fn ->
        grant =
          Repo.one(
            from g in Grant,
              where: g.code_hash == ^code_hash and g.client_id == ^client_id,
              lock: "FOR UPDATE"
          )

        exchange_locked_grant(grant, challenge, redirect_uri, now())
      end)
      |> token_result()
    else
      _ -> {:error, :invalid_grant}
    end
  end

  defp exchange_locked_grant(grant, challenge, redirect_uri, time) do
    cond do
      not active?(grant, time) ->
        :invalid_grant

      redirect_uri != nil and redirect_uri != grant.redirect_uri ->
        :invalid_grant

      not Plug.Crypto.secure_compare(challenge, grant.code_challenge) ->
        :invalid_grant

      grant.code_used_at ->
        revoke_family(grant, time, :code_reuse)

      true ->
        grant = grant |> Ecto.Changeset.change(code_used_at: time) |> Repo.update!()
        issue_pair(grant, grant.scopes, time, :authorization_code)
    end
  end

  def refresh(%Client{id: client_id}, raw, scope_param) when is_binary(raw) do
    refresh_hash = hash(raw)

    Repo.transaction(fn ->
      # Read the token's mutable fields only after taking the family lock. Another
      # request may have rotated this token while this transaction waited for the lock.
      grant =
        Repo.one(
          from g in Grant,
            join: t in TokenPair,
            on: t.grant_id == g.id,
            where: t.refresh_hash == ^refresh_hash and g.client_id == ^client_id,
            lock: fragment("FOR UPDATE OF ?", g)
        )

      time = now()

      if active?(grant, time) do
        refresh_locked_grant(
          grant,
          Repo.get_by!(TokenPair, refresh_hash: refresh_hash),
          scope_param,
          time
        )
      else
        :invalid_grant
      end
    end)
    |> token_result()
  end

  def refresh(_client, _raw, _scope_param), do: {:error, :invalid_grant}

  defp refresh_locked_grant(grant, pair, scope_param, time) do
    if pair.refresh_used_at do
      revoke_family(grant, time, :refresh_reuse)
    else
      case parse_scopes(scope_param, grant.scopes, grant.scopes) do
        {:ok, scopes} ->
          pair |> Ecto.Changeset.change(refresh_used_at: time) |> Repo.update!()
          issue_pair(grant, scopes, time, :refresh_token)

        {:error, :invalid_scope} ->
          :invalid_scope
      end
    end
  end

  defp issue_pair(grant, scopes, time, method) do
    access = random(@access_prefix)
    refresh = random("argus_oauth_refresh_")

    Repo.insert!(%TokenPair{
      grant_id: grant.id,
      scopes: scopes,
      access_hash: hash(access),
      refresh_hash: hash(refresh),
      access_expires_at: DateTime.add(time, @access_lifetime)
    })

    grant
    |> Ecto.Changeset.change(expires_at: DateTime.add(time, @refresh_lifetime))
    |> Repo.update!()

    {:issued, grant, method,
     %{
       access_token: access,
       refresh_token: refresh,
       token_type: "Bearer",
       expires_in: @access_lifetime,
       scope: Enum.join(scopes, " ")
     }}
  end

  defp token_result({:ok, {:issued, grant, method, tokens}}) do
    audit(:tokens_issued, grant, method)
    {:ok, tokens}
  end

  defp token_result({:ok, {:revoked, grant, reason}}) do
    audit(:family_revoked, grant, reason)
    {:error, :invalid_grant}
  end

  defp token_result({:ok, error}), do: {:error, error}

  defp revoke_family(grant, time, reason) do
    grant |> Ecto.Changeset.change(revoked_at: time) |> Repo.update!()
    {:revoked, grant, reason}
  end

  def revoke_token(%Client{id: client_id}, raw) when is_binary(raw) do
    hash = hash(raw)
    time = now()

    grants =
      from t in TokenPair,
        where:
          t.refresh_hash == ^hash or (t.access_hash == ^hash and t.access_expires_at > ^time),
        select: t.grant_id

    query =
      from g in Grant,
        where: g.client_id == ^client_id and g.id in subquery(grants),
        where: is_nil(g.revoked_at) and g.expires_at > ^time,
        select: g

    {_count, revoked} = Repo.update_all(query, set: [revoked_at: time])
    Enum.each(revoked, &audit(:family_revoked, &1, :client_request))
    :ok
  end

  def authenticate_access(raw) do
    time = now()

    Repo.one(
      from t in TokenPair,
        join: g in assoc(t, :grant),
        join: u in assoc(g, :user),
        where: t.access_hash == ^hash(raw) and t.access_expires_at > ^time,
        where: is_nil(g.revoked_at) and g.expires_at > ^time,
        select: {u, t.scopes, g.id}
    )
  end

  def record_api_use(grant_id) do
    time = now()

    from(g in Grant,
      where: g.id == ^grant_id and is_nil(g.revoked_at),
      where: is_nil(g.last_used_at) or g.last_used_at < ^time
    )
    |> Repo.update_all(set: [last_used_at: time])

    :ok
  end

  def list_connected_apps(%Scope{user: %User{id: user_id}}) do
    time = now()

    Repo.all(
      from g in Grant,
        join: c in assoc(g, :client),
        where: g.user_id == ^user_id and is_nil(g.revoked_at) and g.expires_at > ^time,
        select: {c.id, c.name, g.scopes, g.last_used_at}
    )
    |> Enum.group_by(fn {id, name, _, _} -> {id, name} end)
    |> Enum.map(fn {{id, name}, rows} ->
      scopes = rows |> Enum.flat_map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort()

      last_used_at =
        rows
        |> Enum.map(&elem(&1, 3))
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)

      %{id: id, name: name, scopes: scopes, last_used_at: last_used_at}
    end)
    |> Enum.sort_by(&{&1.name, &1.id})
  end

  def revoke_connected_app(%Scope{user: %User{id: user_id}}, client_id)
      when is_integer(client_id) and client_id > 0 and client_id <= 9_223_372_036_854_775_807 do
    time = now()

    query =
      from g in Grant,
        where: g.user_id == ^user_id and g.client_id == ^client_id,
        where: is_nil(g.revoked_at) and g.expires_at > ^time,
        select: g

    case Repo.update_all(query, set: [revoked_at: time]) do
      {0, []} ->
        {:error, :not_found}

      {_count, revoked} ->
        Enum.each(revoked, &audit(:user_revoked, &1))
        :ok
    end
  end

  def revoke_connected_app(_scope, _client_id), do: {:error, :not_found}

  def prune_inactive_grants do
    time = now()

    {count, _} =
      from(g in Grant, where: g.expires_at <= ^time or not is_nil(g.revoked_at))
      |> Repo.delete_all()

    count
  end

  defp active?(%Grant{revoked_at: nil, expires_at: expires_at}, time),
    do: DateTime.after?(expires_at, time)

  defp active?(_grant, _time), do: false

  defp valid_verifier?(verifier) when is_binary(verifier),
    do: Regex.match?(~r/\A[A-Za-z0-9._~-]{43,128}\z/, verifier)

  defp valid_verifier?(_verifier), do: false

  defp audit(event, grant, reason \\ nil) do
    Logger.info(fn ->
      "oauth.#{event} user_id=#{grant.user_id} client_id=#{grant.client_id} " <>
        "grant_id=#{grant.id} scopes=#{Enum.join(grant.scopes, ",")} reason=#{reason || "none"}"
    end)
  end

  defp now, do: DateTime.utc_now(:second)
  defp hash(value), do: :crypto.hash(:sha256, value)

  defp random(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
end
