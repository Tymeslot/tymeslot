defmodule Tymeslot.Mailer.CustomSenderRuntimeConfigTest do
  @moduledoc """
  How `config/runtime.exs` reads the variables that pin the admin settings
  letting users send from their own email server, and through a connected
  Microsoft account.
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

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  for {var, key} <- [
        {"CUSTOM_SENDER_ENABLED", :custom_sender_enabled},
        {"CUSTOM_SENDER_GOOGLE_ENABLED", :custom_sender_google_enabled},
        {"CUSTOM_SENDER_MICROSOFT_ENABLED", :custom_sender_microsoft_enabled}
      ] do
    describe var do
      @env_var var
      @key key

      setup do
        previous = System.get_env(@env_var)

        on_exit(fn ->
          if previous, do: System.put_env(@env_var, previous), else: System.delete_env(@env_var)
        end)
      end

      test "unset or empty leaves the setting to the admin panel" do
        for value <- [nil, ""] do
          if value, do: System.put_env(@env_var, value), else: System.delete_env(@env_var)
          refute Keyword.has_key?(runtime_config(), @key)
        end
      end

      test "on values enable the setting, whatever their case" do
        for value <- ["true", "TRUE", "1", "yes", "Yes"] do
          System.put_env(@env_var, value)
          assert runtime_config()[@key] == true, "expected #{inspect(value)} to enable"
        end
      end

      test "off values disable the setting, whatever their case" do
        for value <- ["false", "FALSE", "0", "no", "No"] do
          System.put_env(@env_var, value)
          assert runtime_config()[@key] == false, "expected #{inspect(value)} to disable"
        end
      end

      test "an unrecognised value leaves the setting to the admin panel" do
        for value <- ["on", "enabled", "2"] do
          System.put_env(@env_var, value)
          refute Keyword.has_key?(runtime_config(), @key)
        end
      end

      # A value that pins the setting must also be one the runtime parse applies,
      # or the admin page would show a pinned value that never took effect; and a
      # value the parse applies must pin, or the admin page could override it.
      test "a value pins the setting exactly when runtime.exs applies it" do
        for value <- ["TRUE", "No", "1", "on", " true", "  ", ""] do
          System.put_env(@env_var, value)
          {pins, _unrecognised} = EnvPins.from_env(%{@env_var => value})

          assert Map.has_key?(pins, @key) == Keyword.has_key?(runtime_config(), @key),
                 "pin and runtime config disagree for #{inspect(value)}"
        end
      end
    end
  end

  defp runtime_config do
    @runtime_exs
    |> Reader.read!(env: :test, target: :host)
    |> Keyword.get(:tymeslot, [])
  end
end
