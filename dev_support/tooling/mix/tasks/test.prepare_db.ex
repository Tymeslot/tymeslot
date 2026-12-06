defmodule Mix.Tasks.Test.PrepareDb do
  @shortdoc "Creates and migrates the test database, rebuilding it when a migration it ran has changed"

  @moduledoc """
  Creates and migrates the test database, first dropping it when an applied
  migration or an input file has changed since it was migrated (see
  `Tymeslot.TestDatabase`). The test aliases run it before every suite.

      $ mix test.prepare_db -r Tymeslot.Repo
      $ mix test.prepare_db -r Tymeslot.Repo -r Tymeslot.SaasRepo --input priv/saas_repo/legal_versions

  Every `-r` repo must name the same database; they are migrated in the
  order given. `--input` names a directory, relative to the project, whose
  files migrations read.
  """

  use Mix.Task

  alias Ecto.Migrator
  alias Mix.Tasks.Ecto.Create
  alias Mix.Tasks.Ecto.Migrate
  alias Tymeslot.TestDatabase

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args, strict: [repo: :keep, input: :keep], aliases: [r: :repo])

    Mix.Task.run("app.config")

    repos = opts |> Keyword.get_values(:repo) |> Enum.map(&Module.safe_concat([&1]))
    if repos == [], do: Mix.raise("test.prepare_db needs at least one -r repo")
    config = shared_config(repos)

    sources =
      Enum.map(repos, fn repo ->
        %{
          name: inspect(repo),
          path: Migrator.migrations_path(repo),
          table: Keyword.get(repo.config(), :migration_source, "schema_migrations")
        }
      end)

    {:ok, _apps} = Application.ensure_all_started(:postgrex)

    build = fn -> build(repos) end

    case TestDatabase.prepare(config, sources, Keyword.get_values(opts, :input), build) do
      :ok ->
        :ok

      {:rebuilt, reason} ->
        Mix.shell().info("Rebuilt test database #{config[:database]}: #{reason}")
    end
  end

  defp shared_config([repo | rest]) do
    config = repo.config()

    for other <- rest, other.config()[:database] != config[:database] do
      Mix.raise("#{inspect(other)} does not use #{inspect(repo)}'s database #{config[:database]}")
    end

    config
  end

  # Through the task modules rather than `Mix.Task.run/2`, which would resolve
  # `ecto.migrate` to a project's alias of it and run each task once only.
  defp build([first | _rest] = repos) do
    Create.run(["-r", inspect(first), "--quiet"])
    Enum.each(repos, &Migrate.run(["-r", inspect(&1), "--quiet"]))
  end
end
