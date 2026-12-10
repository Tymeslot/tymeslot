defmodule Tymeslot.Mailer.CustomSenderRuntimeConfigTest do
  @moduledoc """
  How `config/runtime.exs` reads `CUSTOM_SENDER_ENABLED`, the variable that
  pins the admin setting letting users send from their own email server.
  Unset leaves the decision to the admin panel. Which values pin the setting
  is `Tymeslot.AppSettings.EnvPins`'s concern, covered by its own tests.
  """

  # Runtime config reads the OS environment; these tests must run synchronously.
  use ExUnit.Case, async: false

  @moduletag :emails
  @moduletag :unit
  @moduletag sync: :system_env

  alias Config.Reader
  alias Tymeslot.AppSettings.EnvPins

  @env_var "CUSTOM_SENDER_ENABLED"
  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  setup do
    previous = System.get_env(@env_var)

    on_exit(fn ->
      if previous, do: System.put_env(@env_var, previous), else: System.delete_env(@env_var)
    end)

    :ok
  end

  test "unset or empty leaves the setting to the admin panel" do
    for value <- [nil, ""] do
      if value, do: System.put_env(@env_var, value), else: System.delete_env(@env_var)
      config = runtime_config()
      refute Keyword.has_key?(config, :custom_sender_enabled)
    end
  end

  test "on values enable the feature, whatever their case" do
    for value <- ["true", "TRUE", "1", "yes", "Yes"] do
      System.put_env(@env_var, value)
      config = runtime_config()
      assert config[:custom_sender_enabled] == true, "expected #{inspect(value)} to enable"
    end
  end

  test "off values disable the feature, whatever their case" do
    for value <- ["false", "FALSE", "0", "no", "No"] do
      System.put_env(@env_var, value)
      config = runtime_config()
      assert config[:custom_sender_enabled] == false, "expected #{inspect(value)} to disable"
    end
  end

  test "an unrecognised value leaves the setting to the admin panel" do
    for value <- ["on", "enabled", "2"] do
      System.put_env(@env_var, value)
      config = runtime_config()
      refute Keyword.has_key?(config, :custom_sender_enabled)
    end
  end

  # A value that pins the setting must also be one the runtime parse applies,
  # or the admin page would show a pinned value that never took effect; and a
  # value the parse applies must pin, or the admin page could override it.
  test "a value pins the setting exactly when runtime.exs applies it" do
    for value <- ["TRUE", "No", "1", "on", " true", "  ", ""] do
      System.put_env(@env_var, value)
      {pins, _unrecognised} = EnvPins.from_env(%{@env_var => value})

      assert Map.has_key?(pins, :custom_sender_enabled) ==
               Keyword.has_key?(runtime_config(), :custom_sender_enabled),
             "pin and runtime config disagree for #{inspect(value)}"
    end
  end

  defp runtime_config do
    @runtime_exs
    |> Reader.read!(env: :test, target: :host)
    |> Keyword.get(:tymeslot, [])
  end
end
