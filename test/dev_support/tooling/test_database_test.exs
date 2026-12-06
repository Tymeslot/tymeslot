defmodule Tymeslot.TestDatabaseTest do
  # One repo module, started and stopped by every preparation, so the tests
  # take turns.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ecto.Adapters.Postgres
  alias Ecto.Migrator
  alias Tymeslot.TestDatabase
  alias Tymeslot.TestDatabaseTest.Repo

  @moduletag :dev_support
  @moduletag :tmp_dir
  @moduletag sync: [:migrations, :app_env, :file_system, :global_state]

  defmodule Repo do
    use Ecto.Repo, otp_app: :tymeslot, adapter: Ecto.Adapters.Postgres
  end

  setup %{tmp_dir: tmp_dir} do
    database = "tymeslot_test_prepare_db_#{System.unique_integer([:positive])}"

    config =
      Tymeslot.Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password])
      |> Keyword.put(:database, database)

    migrations = Path.join(tmp_dir, "migrations")
    inputs = Path.join(tmp_dir, "inputs")
    File.mkdir_p!(migrations)
    File.mkdir_p!(inputs)

    on_exit(fn ->
      Application.delete_env(:tymeslot, Repo)
      Postgres.storage_down(config)
    end)

    source = %{name: "Repo", path: migrations, table: "schema_migrations"}
    {:ok, config: config, source: source, inputs: inputs}
  end

  test "a database prepared again unchanged is kept", ctx do
    write_migration(ctx, 1, "v1")

    assert prepare(ctx) == :ok
    insert_row(ctx, "kept")
    assert prepare(ctx) == :ok
    assert rows(ctx, "markers") == ["v1", "kept"]
  end

  test "a migration added since migrates forward without a rebuild", ctx do
    write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok
    insert_row(ctx, "kept")

    write_migration(ctx, 2, "v2")

    assert prepare(ctx) == :ok
    assert rows(ctx, "markers") == ["v1", "kept", "v2"]
  end

  test "an applied migration edited since rebuilds the database from the new content", ctx do
    file = write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok
    insert_row(ctx, "lost")

    write_migration(ctx, 1, "v1 edited")

    assert prepare(ctx) == {:rebuilt, "#{Path.basename(file)} has changed since it ran"}
    assert rows(ctx, "markers") == ["v1 edited"]
    assert prepare(ctx) == :ok
  end

  test "an applied migration whose file is gone rebuilds the database", ctx do
    write_migration(ctx, 1, "v1")
    file = write_migration(ctx, 2, "v2")
    assert prepare(ctx) == :ok

    File.rm!(file)

    assert prepare(ctx) == {:rebuilt, "migration 2 ran but its file is gone"}
    assert rows(ctx, "markers") == ["v1"]
  end

  test "a database migrated before its content was recorded is rebuilt", ctx do
    file = write_migration(ctx, 1, "v1")
    build(ctx)

    assert prepare(ctx) ==
             {:rebuilt, "#{Path.basename(file)} ran before its content was recorded"}
  end

  test "an input file edited since it was read rebuilds the database", ctx do
    input = Path.join(ctx.inputs, "privacy-1.9.html")
    File.write!(input, "<p>old</p>")
    write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok

    File.write!(input, "<p>new</p>")

    assert prepare(ctx) == {:rebuilt, "#{input} has changed since it was read"}
    assert prepare(ctx) == :ok
  end

  test "an input file added since does not rebuild the database, and one removed does", ctx do
    write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok

    input = Path.join(ctx.inputs, "terms-1.0.html")
    File.write!(input, "<p>terms</p>")
    assert prepare(ctx) == :ok

    File.rm!(input)
    assert prepare(ctx) == {:rebuilt, "#{input} is gone"}
  end

  test "another run's migrations recorded in the same database are left to that run", ctx do
    write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok

    # A second repository sharing the database: its own migrations and table.
    other_dir = Path.join(ctx.tmp_dir, "other")
    File.mkdir_p!(other_dir)
    other = %{name: "OtherRepo", path: other_dir, table: "schema_migrations_other"}

    File.write!(Path.join(other_dir, "5_other.exs"), migration_source(5, "other"))
    other_ctx = %{ctx | source: other}
    assert prepare(other_ctx) == :ok

    File.write!(Path.join(other_dir, "5_other.exs"), migration_source(5, "other edited"))

    # The first run does not look at the other repository's migrations.
    assert prepare(ctx) == :ok
    assert {:rebuilt, _reason} = prepare(other_ctx)
  end

  test "a stale database another run is connected to is not dropped", ctx do
    write_migration(ctx, 1, "v1")
    assert prepare(ctx) == :ok
    write_migration(ctx, 1, "v1 edited")

    {:ok, other_run} = Postgrex.start_link(ctx.config)
    Postgrex.query!(other_run, "SELECT 1", [])

    assert_raise RuntimeError, ~r/is stale .* but another run is using it/, fn -> prepare(ctx) end
    assert rows(ctx, "markers") == ["v1"]

    GenServer.stop(other_run)
  end

  defp prepare(ctx) do
    TestDatabase.prepare(ctx.config, [ctx.source], [ctx.inputs], fn -> build(ctx) end)
  end

  # What `mix test.prepare_db` does through the Ecto tasks: create, then
  # migrate. Migration files are compiled on every run, so the redefinition
  # warnings are kept out of the test output.
  defp build(ctx) do
    _already_up = Postgres.storage_up(ctx.config)
    Application.put_env(:tymeslot, Repo, [migration_source: ctx.source.table] ++ ctx.config)

    capture_io(:stderr, fn ->
      {:ok, _migrated, _apps} =
        Migrator.with_repo(Repo, fn repo ->
          Migrator.run(repo, ctx.source.path, :up, all: true, log: false)
        end)
    end)
  end

  defp write_migration(ctx, version, marker) do
    path = Path.join(ctx.source.path, "#{version}_marker#{version}.exs")
    File.write!(path, migration_source(version, marker))
    path
  end

  # Each version adds its marker row, creating the table the first time. The
  # module name is unique to the version so files never collide.
  defp migration_source(version, marker) do
    """
    defmodule Tymeslot.TestDatabaseTest.Migration#{version} do
      use Ecto.Migration

      def change do
        execute "CREATE TABLE IF NOT EXISTS markers (id serial PRIMARY KEY, content text)", ""
        execute "INSERT INTO markers (content) VALUES ('#{marker}')", ""
      end
    end
    """
  end

  defp insert_row(ctx, content) do
    query!(ctx, "INSERT INTO markers (content) VALUES ($1)", [content])
  end

  defp rows(ctx, table) do
    ctx
    |> query!("SELECT content FROM #{table} ORDER BY id", [])
    |> Map.fetch!(:rows)
    |> List.flatten()
  end

  defp query!(ctx, sql, params) do
    {:ok, conn} = Postgrex.start_link(ctx.config)

    try do
      Postgrex.query!(conn, sql, params)
    after
      GenServer.stop(conn)
    end
  end
end
