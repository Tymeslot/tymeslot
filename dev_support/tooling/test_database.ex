defmodule Tymeslot.TestDatabase do
  @moduledoc """
  Prepares a local test database: drops it first when its content no longer
  matches the files that produced it, then has it created and migrated.

  `ecto.migrate` tracks migrations by version alone. A migration edited after
  it ran, or a file it reads (a legal snapshot) edited since, leaves a test
  database holding the old result for good, and a test comparing that result
  with the file fails on every local run while CI, which starts from an empty
  database, passes. So the database's comment records a digest of every
  migration and input file once it is migrated, and the next preparation
  drops the database when:

    * an applied migration's file is gone, or its digest differs from the
      recorded one or was never recorded (a database migrated before digests
      were kept, or by a run that stopped between migrating and recording);
    * a recorded input file is gone or has changed.

  A migration added since only migrates forward. Each run checks only the
  migrations and inputs it was given, so Core and SaaS can prepare one
  database without rebuilding it for each other.

  The whole preparation holds a session advisory lock on the maintenance
  database, keyed by the database's name, so two runs preparing the same
  database take turns. A stale database another run is still connected to is
  never dropped: `DROP DATABASE` refuses, and the preparation raises saying so.
  """

  @typedoc """
  One repository's migrations: the name its keys are recorded under (the
  repo module), the migrations directory, and its migration source table.
  """
  @type source :: %{name: String.t(), path: Path.t(), table: String.t()}

  @connection_keys [:hostname, :port, :username, :password, :socket_dir, :socket, :ssl]

  # `DROP DATABASE` waits for a checkpoint, which outlasts Postgrex's 15-second
  # default when parallel test partitions keep the disk busy.
  @drop_timeout 60_000

  @doc """
  Prepares the database `config` names (a repo configuration). `build` creates
  and migrates it; it runs after any drop, and the digests are recorded once
  it returns.

  Returns `:ok`, or `{:rebuilt, reason}` when the database was dropped first.
  """
  @spec prepare(keyword(), [source()], [Path.t()], (-> any())) :: :ok | {:rebuilt, String.t()}
  def prepare(config, sources, inputs, build) do
    database = Keyword.fetch!(config, :database)
    admin = connect!(config, Keyword.get(config, :maintenance_database, "postgres"))

    try do
      # Waits for as long as another run takes to migrate the same database.
      Postgrex.query!(admin, "SELECT pg_advisory_lock(hashtext($1))", [lock_key(database)],
        timeout: :infinity
      )

      result = drop_if_stale(admin, config, sources, inputs)
      build.()

      record!(
        admin,
        database,
        Map.merge(recorded(admin, database) || %{}, digests(sources, inputs))
      )

      result
    after
      GenServer.stop(admin)
    end
  end

  defp lock_key(database), do: "tymeslot test database " <> database

  defp drop_if_stale(admin, config, sources, inputs) do
    database = Keyword.fetch!(config, :database)
    recorded = recorded(admin, database)

    case recorded && stale_reason(config, sources, inputs, recorded) do
      reason when is_binary(reason) ->
        drop!(admin, database, reason)
        {:rebuilt, reason}

      _fresh ->
        :ok
    end
  end

  # The digests in the database's comment; nil when there is no database.
  defp recorded(admin, database) do
    query = "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname = $1"

    case Postgrex.query!(admin, query, [database]).rows do
      [] -> nil
      [[comment]] -> decode(comment)
    end
  end

  defp decode(nil), do: %{}

  defp decode(comment) do
    case Jason.decode(comment) do
      {:ok, %{"digests" => digests}} when is_map(digests) -> digests
      _unreadable -> %{}
    end
  end

  defp stale_reason(config, sources, inputs, recorded) do
    conn = connect!(config, Keyword.fetch!(config, :database))

    try do
      Enum.find_value(sources, &migration_reason(conn, &1, recorded)) ||
        input_reason(inputs, recorded)
    after
      GenServer.stop(conn)
    end
  end

  defp migration_reason(conn, source, recorded) do
    files = Map.new(migration_files(source.path), &{version(&1), &1})

    conn
    |> applied_versions(source.table)
    |> Enum.find_value(fn version ->
      case files do
        %{^version => file} -> changed_reason(source, file, recorded)
        %{} -> "migration #{version} ran but its file is gone"
      end
    end)
  end

  defp changed_reason(source, file, recorded) do
    case Map.fetch(recorded, migration_key(source, file)) do
      {:ok, digest} ->
        if digest != digest(Path.join(source.path, file)),
          do: "#{file} has changed since it ran"

      :error ->
        "#{file} ran before its content was recorded"
    end
  end

  defp applied_versions(conn, table) do
    if Postgrex.query!(conn, "SELECT to_regclass($1) IS NOT NULL", [table]).rows == [[true]] do
      List.flatten(Postgrex.query!(conn, ~s(SELECT version FROM "#{table}"), []).rows)
    else
      []
    end
  end

  defp input_reason(inputs, recorded) do
    Enum.find_value(input_files(inputs), fn path ->
      case Map.fetch(recorded, input_key(path)) do
        {:ok, digest} -> if digest != digest(path), do: "#{path} has changed since it was read"
        :error -> nil
      end
    end) || gone_input_reason(inputs, recorded)
  end

  defp gone_input_reason(inputs, recorded) do
    prefixes = Enum.map(inputs, &input_key(String.trim_trailing(&1, "/") <> "/"))

    Enum.find_value(recorded, fn {key, _digest} ->
      if String.starts_with?(key, prefixes) and not File.exists?(input_path(key)),
        do: "#{input_path(key)} is gone"
    end)
  end

  defp drop!(admin, database, reason) do
    case Postgrex.query(admin, ~s(DROP DATABASE "#{database}"), [], timeout: @drop_timeout) do
      {:ok, _result} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{code: :object_in_use}}} ->
        raise "Test database #{database} is stale (#{reason}) but another run is using it. " <>
                "Run again once it has finished."
    end
  end

  defp record!(admin, database, digests) do
    comment = Jason.encode!(%{digests: digests})

    [[statement]] =
      Postgrex.query!(
        admin,
        "SELECT format('COMMENT ON DATABASE %I IS %L', $1::text, $2::text)",
        [
          database,
          comment
        ]
      ).rows

    Postgrex.query!(admin, statement, [])
    :ok
  end

  defp digests(sources, inputs) do
    migrations =
      for source <- sources, file <- migration_files(source.path), into: %{} do
        {migration_key(source, file), digest(Path.join(source.path, file))}
      end

    Map.merge(migrations, Map.new(input_files(inputs), &{input_key(&1), digest(&1)}))
  end

  defp migration_files(path) do
    path
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/^\d+_.*\.exs$/))
  end

  defp version(file), do: file |> Integer.parse() |> elem(0)

  defp input_files(inputs) do
    Enum.flat_map(inputs, fn dir ->
      dir |> Path.join("**") |> Path.wildcard() |> Enum.filter(&File.regular?/1)
    end)
  end

  defp migration_key(source, file), do: "#{source.name}/#{file}"
  defp input_key(path), do: "input:" <> path
  defp input_path("input:" <> path), do: path

  defp digest(path) do
    :sha256 |> :crypto.hash(File.read!(path)) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  defp connect!(config, database) do
    opts =
      config
      |> Keyword.take(@connection_keys)
      |> Keyword.merge(database: database, pool_size: 1, backoff_type: :stop)

    {:ok, conn} = Postgrex.start_link(opts)
    conn
  end
end
