defmodule Tymeslot.AppEnv do
  @moduledoc """
  Reads application env and OS environment variables, honouring a test's own
  overrides.

  Every runtime read of either under `lib/` goes through here rather than
  `Application` or `System` (enforced by `CredoChecks.AppEnvAccessor`). Each
  function mirrors its `Application` namesake, and `get_system_env/1` mirrors
  `System.get_env/1`.

  A test can override a `:tymeslot` key for itself alone with
  `Tymeslot.ConfigTestHelpers.with_scoped_config/2,3`, and an environment
  variable with `with_scoped_system_env/1`. The override lives in
  the test's process dictionary, so it reaches the processes working for that
  test (`Tymeslot.ProcessScope` says which) and no other test running
  alongside, and it disappears with the test process. Outside the test suite
  nothing stores an override, and each read costs one dictionary lookup on
  top of the plain one.
  """

  alias Tymeslot.ProcessScope

  @overrides_key :"$tymeslot_app_env_overrides"

  @doc false
  # The process-dictionary key holding a test's overrides: a map of
  # `{app, key}`, or `{:system, name}` for an environment variable, to
  # `{:value, value}`, or to `:unset` for one the test wants read as missing.
  @spec overrides_key() :: atom()
  def overrides_key, do: @overrides_key

  @doc "As `Application.get_env/3`."
  @spec get_env(atom(), atom(), term()) :: term()
  def get_env(app, key, default \\ nil) do
    case fetch_env(app, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  @doc "As `Application.fetch_env/2`."
  @spec fetch_env(atom(), atom()) :: {:ok, term()} | :error
  def fetch_env(app, key) do
    case override(app, key) do
      {:ok, {:value, value}} -> {:ok, value}
      {:ok, :unset} -> :error
      :error -> Application.fetch_env(app, key)
    end
  end

  @doc "As `Application.fetch_env!/2`."
  @spec fetch_env!(atom(), atom()) :: term()
  def fetch_env!(app, key) do
    case fetch_env(app, key) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError, "application env #{inspect(key)} for #{inspect(app)} is not set"
    end
  end

  @doc """
  As `Application.fetch_env/2`, ignoring any test override: the value the
  whole node shares. For code that reads a value in order to write it back
  node-wide, which would otherwise copy a test's own override into every
  test's env.
  """
  @spec fetch_node_env(atom(), atom()) :: {:ok, term()} | :error
  def fetch_node_env(app, key), do: Application.fetch_env(app, key)

  @doc "As `System.get_env/1`."
  @spec get_system_env(String.t()) :: String.t() | nil
  def get_system_env(name) when is_binary(name) do
    case override(:system, name) do
      {:ok, {:value, value}} -> value
      {:ok, :unset} -> nil
      :error -> System.get_env(name)
    end
  end

  defp override(app, key), do: ProcessScope.find(@overrides_key, &Map.fetch(&1, {app, key}))
end
