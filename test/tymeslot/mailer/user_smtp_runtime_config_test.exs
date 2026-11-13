defmodule Tymeslot.Mailer.UserSmtpRuntimeConfigTest do
  @moduledoc "Verifies the deployment opt-in for user-owned SMTP connections."

  # Runtime config reads the OS environment; these tests must run synchronously.
  use ExUnit.Case, async: false

  @moduletag :mailer
  @moduletag :unit

  alias Config.Reader

  @env_var "USER_SMTP_ENABLED"
  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  setup do
    previous = System.get_env(@env_var)

    on_exit(fn ->
      if previous, do: System.put_env(@env_var, previous), else: System.delete_env(@env_var)
    end)

    :ok
  end

  test "unset or empty preserves the default or overlay configuration" do
    for value <- [nil, ""] do
      if value, do: System.put_env(@env_var, value), else: System.delete_env(@env_var)
      refute Keyword.has_key?(runtime_config(), :user_smtp_enabled)
    end
  end

  test "on values enable the boundary, whatever their case or padding" do
    for value <- ["true", "TRUE", " 1 ", "yes", "On"] do
      System.put_env(@env_var, value)
      assert runtime_config()[:user_smtp_enabled] == true, "expected #{inspect(value)} to enable"
    end
  end

  test "off values disable the boundary, whatever their case or padding" do
    for value <- ["false", "FALSE", " 0 ", "no", "Off"] do
      System.put_env(@env_var, value)

      assert runtime_config()[:user_smtp_enabled] == false,
             "expected #{inspect(value)} to disable"
    end
  end

  test "a value that is neither on nor off refuses startup" do
    for value <- ["flase", "enabled", "2"] do
      System.put_env(@env_var, value)

      assert_raise RuntimeError, ~r/^USER_SMTP_ENABLED must be true or false, got: /, fn ->
        runtime_config()
      end
    end
  end

  defp runtime_config do
    @runtime_exs
    |> Reader.read!(env: :test, target: :host)
    |> Keyword.get(:tymeslot, [])
  end
end
