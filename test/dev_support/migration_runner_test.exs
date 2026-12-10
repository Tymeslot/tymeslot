defmodule Tymeslot.Test.MigrationRunnerTest do
  use Tymeslot.DataCase, async: true

  alias Ecto.Migrator
  alias Tymeslot.Test.MigrationRunner

  @moduletag :dev_support
  @moduletag :tmp_dir

  # Each test names its own fixture module and version, so no test meets a
  # module another one loaded.
  setup %{tmp_dir: tmp_dir, fixture: {module, version}} do
    dir = Path.join(tmp_dir, "priv")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "#{version}_migration_runner_fixture.exs"), """
    defmodule #{inspect(module)} do
      use Ecto.Migration

      def change, do: nil
    end
    """)

    %{dir: dir, module: module, version: version}
  end

  describe "module/2" do
    # The test aliases migrate from the project's `priv`, while the runner
    # resolves `_build/<env>/lib/<app>/priv`, a symlink to it.
    @tag fixture: {Tymeslot.Repo.Migrations.MigrationRunnerReusedFixture, 29_990_101_000_001}
    test "reuses a migration Ecto.Migrator has already loaded, without compiling it again",
         %{tmp_dir: tmp_dir, dir: dir, module: module, version: version} do
      linked = Path.join(tmp_dir, "build")
      File.ln_s!(dir, linked)

      assert [^version] =
               Migrator.run(Tymeslot.Repo, dir, :up, all: true, migration_lock: false, log: false)

      {loaded, diagnostics} =
        Code.with_diagnostics(fn -> MigrationRunner.module(version, path: linked) end)

      assert loaded == module
      assert diagnostics == []
    end

    @tag fixture: {Tymeslot.Repo.Migrations.MigrationRunnerCompiledFixture, 29_990_101_000_002}
    test "compiles a migration nothing has loaded yet", %{
      dir: dir,
      module: module,
      version: version
    } do
      refute Code.loaded?(module)

      {loaded, diagnostics} =
        Code.with_diagnostics(fn -> MigrationRunner.module(version, path: dir) end)

      assert loaded == module
      assert diagnostics == []
    end
  end
end
