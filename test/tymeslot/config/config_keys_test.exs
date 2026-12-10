defmodule Tymeslot.Config.ConfigKeysTest do
  @moduledoc """
  Every `:tymeslot` key set by `config/config.exs`, or by a file it imports,
  is read somewhere in `lib/`.

  A key nothing reads is configuration that looks load-bearing and does
  nothing: changing it, or the environment variable behind it, has no
  effect. The check evaluates the config files (dev, test and prod) and
  looks each top-level key up in the source by name, as `:key` or `key:`.

  It is a tripwire, not proof that a key is read. `config/runtime.exs` is
  not evaluated, so the keys set only there go unchecked; nested keys
  (`config :tymeslot, :email, support_email: ...`) are not checked at all;
  and a key named like a common atom (`:email`) matches whether or not
  anything reads it as configuration.

  Keys named after a module (`Tymeslot.Mailer`, `TymeslotWeb.Endpoint`)
  configure that module and are skipped.
  """

  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Config.Reader

  @root Path.expand("../../..", __DIR__)

  # Keys with no literal reader in `lib/`:
  #   * `generators`: read by the Phoenix and Ecto generators in Mix tasks.
  #   * `email_adapter_default`: read by `config/runtime.exs`, not `lib/`.
  #   * `test_subscription_mock_hooks`: read by `test/support`.
  @exempt ~w(generators email_adapter_default test_subscription_mock_hooks)a

  describe "the :tymeslot keys in config/" do
    test "are all read by lib/" do
      keys = configured_keys()
      source = lib_source()

      assert length(keys) > 50
      assert unread(keys, source) == []
    end
  end

  describe "unread/2" do
    test "finds a key by its atom or keyword spelling and flags one that is absent" do
      source = """
      Application.get_env(:tymeslot, :read_as_atom)
      opts = [read_as_keyword: 1]
      """

      assert unread([:read_as_atom, :read_as_keyword, :read_by_nobody], source) ==
               [:read_by_nobody]
    end

    test "does not match a key that is only the prefix of another name" do
      assert unread([:email], "Application.get_env(:tymeslot, :email_service)") == [:email]
    end
  end

  defp configured_keys do
    [:dev, :test, :prod]
    |> Enum.flat_map(fn env ->
      @root
      |> Path.join("config/config.exs")
      |> Reader.read!(env: env)
      |> Keyword.get(:tymeslot, [])
      |> Keyword.keys()
    end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 in @exempt or module_name?(&1)))
    |> Enum.sort()
  end

  defp module_name?(key), do: String.starts_with?(Atom.to_string(key), "Elixir.")

  defp lib_source do
    @root
    |> Path.join("lib/**/*.{ex,heex}")
    |> Path.wildcard()
    |> Enum.map_join("\n", &File.read!/1)
  end

  defp unread(keys, source) do
    Enum.reject(keys, fn key ->
      name = Regex.escape(Atom.to_string(key))
      Regex.match?(~r/(:#{name}(?![\w])|(?<![\w:])#{name}:)/, source)
    end)
  end
end
