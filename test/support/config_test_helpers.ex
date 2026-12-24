defmodule Tymeslot.ConfigTestHelpers do
  @moduledoc """
  Helpers for temporarily modifying application configuration in tests.

  This module provides utilities to change application config for the duration
  of a test, with automatic restoration of original values on test exit.

  ## Why Use This?

  Instead of manually saving and restoring config (which is error-prone and verbose):

      test "with feature disabled" do
        previous = Application.get_env(:tymeslot, :feature_flag)
        Application.put_env(:tymeslot, :feature_flag, false)

        on_exit(fn ->
          Application.put_env(:tymeslot, :feature_flag, previous)
        end)

        # test logic
      end

  You can write:

      test "with feature disabled" do
        with_config(:tymeslot, feature_flag: false)
        # test logic - cleanup is automatic
      end

  ## Common Use Cases

  ### Testing with Feature Flags

      test "shows advanced features when enabled" do
        with_config(:tymeslot, advanced_features: true)
        # test with feature enabled
      end

  ### Testing Payment/Stripe Configuration

      test "validates webhook signature in production mode" do
        with_config(:tymeslot, [
          stripe_webhook_secret: "whsec_test_secret"
        ])
        # test with real verification
      end

  ### Testing External Service Configuration

      test "uses custom API endpoint" do
        with_config(:tymeslot, [
          mirotalk_api_url: "https://custom.example.com",
          mirotalk_api_key: "test_key"
        ])
        # test with custom endpoint
      end

  ### In Setup Blocks

      setup do
        setup_config(:tymeslot, registration_enabled: false)
      end

  ## Important Notes

  - Changes are automatically reverted when the test exits (success or failure)
  - Original config values are preserved even if they were `nil` or not set
  - Works with both atom keys and nested config paths
  - Not safe in async tests (application env is global). Use `async: false`,
    or `with_scoped_config/2,3`, which an async test may use.

  ## Scoped overrides

  `with_scoped_config/2,3` overrides `:tymeslot` config for the calling test
  alone. The override sits in the test's process dictionary, where
  `Tymeslot.AppEnv` finds it for the test and the processes working for it
  (its LiveViews, and the tasks those start; `Tymeslot.ProcessScope` says
  which), and it goes when the test process exits. Nothing node-wide changes,
  so the module can stay `async: true`.

      setup do
        with_scoped_config(:tymeslot, meeting_payments_enabled: true)
      end

  It needs three things: the key is read through `Tymeslot.AppEnv` (every
  runtime read under `lib/` is), the reader runs in the test's process tree
  rather than in an application GenServer or a live Oban queue, and it is
  called from the test process: a test body or `setup`, never `setup_all`.

  `with_scoped_system_env/1` does the same for OS environment variables, which
  `lib/` reads through `Tymeslot.AppEnv.get_system_env/1`.
  """

  alias ExUnit.Callbacks
  alias Tymeslot.AppEnv

  # Keys named after a module that only code under `lib/` reads, through
  # `Tymeslot.AppEnv`, so a scoped override reaches every reader.
  @scopable_module_keys [Tymeslot.Security.Password, Tymeslot.Security.SubmitTiming]

  @doc """
  Temporarily sets one or more config values for the current test.

  The config is automatically restored to its original value(s) when the test exits.

  ## Parameters

  - `app` - The application atom (e.g., `:tymeslot`, `:tymeslot_saas`)
  - `config` - Either a keyword list of config changes, or a single `{key, value}` pair

  ## Examples

      # Single config value
      with_config(:tymeslot, :feature_flag, false)

      # Multiple config values
      with_config(:tymeslot, [
        stripe_webhook_secret: "whsec_test",
        registration_enabled: false
      ])

      # Can be called multiple times in a test
      with_config(:tymeslot, logo_links_to_marketing: false)
      with_config(:tymeslot_saas, subscription_required: true)
  """
  @spec with_config(atom(), keyword()) :: :ok
  def with_config(app, config_list) when is_atom(app) and is_list(config_list) do
    # Save original values for all keys we're about to change
    original_values =
      Enum.map(config_list, fn {key, _value} ->
        {key, Application.fetch_env(app, key)}
      end)

    # Apply new config values
    Enum.each(config_list, fn {key, value} ->
      Application.put_env(app, key, value)
    end)

    # Register cleanup to restore original values
    Callbacks.on_exit(fn ->
      Enum.each(original_values, fn {key, original} ->
        case original do
          :error ->
            # If the key wasn't set before, delete it
            Application.delete_env(app, key)

          {:ok, value} ->
            # Restore the original value (including explicit nil)
            Application.put_env(app, key, value)
        end
      end)
    end)
  end

  @spec with_config(atom(), atom(), any()) :: :ok
  def with_config(app, key, value) when is_atom(app) and is_atom(key) do
    with_config(app, [{key, value}])
  end

  @doc """
  Setup helper for use in setup blocks.

  This is equivalent to `with_config/2` but returns `:ok` for convenient use
  in setup blocks.

  ## Examples

      setup do
        setup_config(:tymeslot, [
          logo_links_to_marketing: false,
          registration_enabled: false
        ])
      end

      setup do
        setup_config(:tymeslot, :feature_flag, true)
      end
  """
  @spec setup_config(atom(), keyword()) :: :ok
  def setup_config(app, config_list) when is_list(config_list) do
    with_config(app, config_list)
    :ok
  end

  @spec setup_config(atom(), atom(), any()) :: :ok
  def setup_config(app, key, value) when is_atom(key) do
    with_config(app, key, value)
    :ok
  end

  @doc """
  Overrides `:tymeslot` config for the calling test and the processes working
  for it, without touching the node-wide env. See *Scoped overrides* above.

  Refuses a key named after a module (`Tymeslot.Mailer`, `TymeslotWeb.Endpoint`):
  libraries read those through `Application` themselves, so an override would
  never reach them. `@scopable_module_keys` lists the exceptions.
  """
  @spec with_scoped_config(atom(), keyword()) :: :ok
  def with_scoped_config(:tymeslot, config_list) when is_list(config_list) do
    put_scoped(Enum.map(config_list, fn {key, value} -> {key, {:value, value}} end))
  end

  def with_scoped_config(app, config_list) when is_list(config_list) do
    raise ArgumentError,
          "with_scoped_config/2 overrides :tymeslot only, which Tymeslot.AppEnv reads; " <>
            "got #{inspect(app)}. Use with_config/2 in an async: false module."
  end

  @spec with_scoped_config(atom(), atom(), any()) :: :ok
  def with_scoped_config(app, key, value) when is_atom(key) do
    with_scoped_config(app, [{key, value}])
  end

  @doc """
  Makes a `:tymeslot` key read as unset for the calling test, as
  `Application.delete_env/2` would for the node.
  """
  @spec without_scoped_config(atom(), atom()) :: :ok
  def without_scoped_config(:tymeslot, key) when is_atom(key), do: put_scoped([{key, :unset}])

  @doc """
  Overrides OS environment variables for the calling test and the processes
  working for it; a `nil` value makes the variable read as unset. See *Scoped
  overrides* above. A program the test runs, and code reading `System` itself
  (`config/runtime.exs`, a library), still sees the real environment.

      with_scoped_system_env(%{"RECAPTCHA_SITE_KEY" => "site", "RECAPTCHA_SECRET_KEY" => nil})
  """
  @spec with_scoped_system_env(%{String.t() => String.t() | nil}) :: :ok
  def with_scoped_system_env(vars) when is_map(vars) do
    store_overrides(
      Map.new(vars, fn
        {name, nil} when is_binary(name) ->
          {{:system, name}, :unset}

        {name, value} when is_binary(name) and is_binary(value) ->
          {{:system, name}, {:value, value}}
      end)
    )
  end

  defp put_scoped(entries) do
    store_overrides(
      Map.new(entries, fn {key, entry} ->
        if module_named?(key) do
          raise ArgumentError,
                "#{inspect(key)} is read by a library through Application, so a scoped " <>
                  "override cannot reach it. Use with_config/2 in an async: false module."
        end

        {{:tymeslot, key}, entry}
      end)
    )
  end

  defp store_overrides(entries) do
    stored = Process.get(AppEnv.overrides_key(), %{})
    Process.put(AppEnv.overrides_key(), Map.merge(stored, entries))
    :ok
  end

  defp module_named?(key) when key in @scopable_module_keys, do: false
  defp module_named?(key), do: String.starts_with?(Atom.to_string(key), "Elixir.")
end
