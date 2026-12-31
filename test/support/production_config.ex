defmodule Tymeslot.Test.ProductionConfig do
  @moduledoc """
  The configuration a production release boots with, evaluated from the config
  files under a controlled environment.

  `config/runtime.exs` reads the process environment, so each read replaces it
  wholesale, which keeps whatever the developer's shell exports from changing
  the outcome, and restores it straight afterwards. A module using this runs
  `async: false`, with `@moduletag sync: :system_env`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Config.Reader

  @config_exs Path.expand("../../config/config.exs", __DIR__)
  @runtime_exs Path.expand("../../config/runtime.exs", __DIR__)

  # The least a Docker deployment needs to boot, bar its host. RELEASE_ROOT
  # points the dotenv search away from a developer's own `.env` in the checkout.
  @docker_env %{
    "DEPLOYMENT_TYPE" => "docker",
    "RELEASE_ROOT" => Path.join(System.tmp_dir!(), "tymeslot-no-release-root"),
    "PORT" => "4000",
    "SECRET_KEY_BASE" => String.duplicate("a", 64),
    "DATA_ENCRYPTION_KEY" => String.duplicate("d", 64),
    "DATABASE_URL" => "ecto://user:pass@db.example.com/tymeslot",
    "EMAIL_ADAPTER" => "test",
    "EMAIL_FROM_ADDRESS" => "noreply@example.com",
    "EMAIL_FROM_NAME" => "Tymeslot"
  }

  @type env :: %{optional(String.t()) => String.t() | nil}

  @doc """
  What `config/runtime.exs` sets in production, with `extra_env` on top of a
  Docker deployment's minimum. A nil value leaves the variable unset.
  """
  @spec runtime(env()) :: keyword()
  def runtime(extra_env) do
    original = System.get_env()

    original
    |> Map.take(~w(PATH HOME))
    |> Map.merge(@docker_env)
    |> Map.merge(extra_env)
    |> Map.reject(fn {_name, value} -> is_nil(value) end)
    |> replace_env()

    try do
      {config, _log} = with_log(fn -> Reader.read!(@runtime_exs, env: :prod) end)
      config
    after
      replace_env(original)
    end
  end

  @doc """
  The whole configuration of a release: the build's `config/config.exs`, with
  `runtime/1` over it.
  """
  @spec release(env()) :: keyword()
  def release(extra_env),
    do: @config_exs |> Reader.read!(env: :prod) |> Reader.merge(runtime(extra_env))

  @doc """
  Restores the environment when the test exits. A backstop for `setup`: each
  read restores it too, but a test killed in between would leave the replaced
  one to later modules.
  """
  @spec restore_env_on_exit() :: :ok
  def restore_env_on_exit do
    original = System.get_env()
    on_exit(fn -> replace_env(original) end)
  end

  defp replace_env(env) do
    System.get_env() |> Map.keys() |> Enum.each(&System.delete_env/1)
    System.put_env(env)
  end
end
