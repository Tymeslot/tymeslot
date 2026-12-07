Code.require_file(
  "dev_support/credo_checks/app_env_accessor.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.AppEnvAccessorTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.AppEnvAccessor

  @moduletag :dev_support

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  describe "flagged cases" do
    for fun <- [
          "get_env(:tymeslot, :key)",
          "fetch_env(:tymeslot, :key)",
          "fetch_env!(:tymeslot, :key)"
        ] do
      test "flags Application.#{fun} in lib/" do
        """
        defmodule Tymeslot.Thing do
          def value, do: Application.#{unquote(fun)}
        end
        """
        |> to_source_file("lib/tymeslot/thing.ex")
        |> run_check(AppEnvAccessor)
        |> assert_issue(fn issue -> assert issue.trigger =~ "Application." end)
      end
    end

    test "flags a piped read" do
      """
      defmodule Tymeslot.Thing do
        def value, do: :tymeslot |> Application.get_env(:captcha, [])
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> assert_issue(fn issue -> assert issue.trigger == "Application.get_env" end)
    end

    test "flags a read whose application is not a literal" do
      """
      defmodule Tymeslot.Thing do
        def value(app), do: Application.get_env(app, :key)
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> assert_issue()
    end
  end

  describe "OS environment variables" do
    for read <- [
          ~s|System.get_env("KEY")|,
          ~s|System.get_env("KEY", "default")|,
          ~s|System.fetch_env("KEY")|,
          ~s|System.fetch_env!("KEY")|,
          ~s|"KEY" \|> System.get_env()|
        ] do
      test "flags #{read} once in lib/" do
        """
        defmodule Tymeslot.Thing do
          def value, do: #{unquote(read)}
        end
        """
        |> to_source_file("lib/tymeslot/thing.ex")
        |> run_check(AppEnvAccessor)
        |> assert_issue(fn issue -> assert issue.trigger =~ "System." end)
      end
    end

    test "accepts AppEnv.get_system_env/1 and the whole environment as a map" do
      """
      defmodule Tymeslot.Thing do
        def value, do: Tymeslot.AppEnv.get_system_env("KEY")
        def all, do: System.get_env()
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> refute_issues()
    end

    test "skips the .env loader, which writes the variables it reads" do
      """
      defmodule Tymeslot.Infrastructure.DotenvLoader do
        def value, do: System.get_env("KEY")
      end
      """
      |> to_source_file("lib/tymeslot/infrastructure/dotenv_loader.ex")
      |> run_check(AppEnvAccessor)
      |> refute_issues()
    end
  end

  describe "accepted cases" do
    test "accepts reads of another application's env, direct or piped" do
      """
      defmodule Tymeslot.Thing do
        def exts, do: Application.fetch_env!(:phoenix, :gzippable_exts)
        def enabled, do: :error_tracker |> Application.get_env(:enabled, true)
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> refute_issues()
    end

    test "accepts reads through Tymeslot.AppEnv and compile-time reads" do
      """
      defmodule Tymeslot.Thing do
        @flag Application.compile_env(:tymeslot, :flag, false)
        def value, do: Tymeslot.AppEnv.get_env(:tymeslot, :key)
        def flag, do: @flag
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> refute_issues()
    end

    test "accepts writes, which stay node-wide" do
      """
      defmodule Tymeslot.Thing do
        def store(value), do: Application.put_env(:tymeslot, :key, value)
      end
      """
      |> to_source_file("lib/tymeslot/thing.ex")
      |> run_check(AppEnvAccessor)
      |> refute_issues()
    end

    for path <- [
          "lib/tymeslot/app_env.ex",
          "lib/mix/tasks/tymeslot.thing.ex",
          "test/support/thing.ex",
          "config/runtime.exs"
        ] do
      test "skips #{path}" do
        """
        defmodule Tymeslot.Thing do
          def value, do: Application.get_env(:tymeslot, :key)
        end
        """
        |> to_source_file(unquote(path))
        |> run_check(AppEnvAccessor)
        |> refute_issues()
      end
    end
  end
end
