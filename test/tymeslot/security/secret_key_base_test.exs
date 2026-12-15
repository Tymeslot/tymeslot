defmodule Tymeslot.Security.SecretKeyBaseTest do
  # async: false: the endpoint's config cannot be overridden per test, since
  # Phoenix reads it through Application itself.
  use ExUnit.Case, async: false

  @moduletag :security
  @moduletag sync: :app_env

  alias Tymeslot.Security.SecretKeyBase

  @endpoint TymeslotWeb.Endpoint

  setup do
    original = Application.get_env(:tymeslot, @endpoint)
    on_exit(fn -> Application.put_env(:tymeslot, @endpoint, original) end)
    %{original: original}
  end

  defp put_secret_key_base(original, value),
    do: Application.put_env(:tymeslot, @endpoint, Keyword.put(original, :secret_key_base, value))

  test "get/0 and fetch!/0 return the endpoint's configured secret", %{original: original} do
    put_secret_key_base(original, String.duplicate("s", 64))

    assert SecretKeyBase.get() == String.duplicate("s", 64)
    assert SecretKeyBase.fetch!() == String.duplicate("s", 64)
  end

  test "get/0 returns nil when no secret is configured", %{original: original} do
    put_secret_key_base(original, nil)

    assert SecretKeyBase.get() == nil
  end

  test "fetch!/0 raises when no secret is configured", %{original: original} do
    put_secret_key_base(original, nil)

    assert_raise ArgumentError, ~r/no secret_key_base/, fn -> SecretKeyBase.fetch!() end
  end
end
