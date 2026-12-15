defmodule Tymeslot.Infrastructure.PersistedSecretsTest do
  use ExUnit.Case, async: true

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_system_env: 1]

  alias Tymeslot.Infrastructure.PersistedSecrets

  @moduletag :infrastructure
  @moduletag :security
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    with_scoped_system_env(%{
      "SECRET_KEY_BASE" => nil,
      "DATA_ENCRYPTION_KEY" => nil,
      "DATA_ENCRYPTION_KEYS" => nil
    })

    File.write!(Path.join(tmp_dir, ".secret_key_base"), "kept-secret")
    File.write!(Path.join(tmp_dir, ".data_encryption_key"), "kept-key")
    :ok
  end

  test "an unset or blank secret is read from the volume", %{tmp_dir: tmp_dir} do
    assert PersistedSecrets.secret_key_base(tmp_dir) == "kept-secret"
    assert PersistedSecrets.data_encryption_key(tmp_dir) == "kept-key"

    with_scoped_system_env(%{"SECRET_KEY_BASE" => "", "DATA_ENCRYPTION_KEY" => " "})

    assert PersistedSecrets.secret_key_base(tmp_dir) == "kept-secret"
    assert PersistedSecrets.data_encryption_key(tmp_dir) == "kept-key"
  end

  test "the environment wins over the volume", %{tmp_dir: tmp_dir} do
    with_scoped_system_env(%{"SECRET_KEY_BASE" => "set", "DATA_ENCRYPTION_KEY" => "set-key"})

    assert PersistedSecrets.secret_key_base(tmp_dir) == "set"
    assert PersistedSecrets.data_encryption_key(tmp_dir) == "set-key"
  end

  test "a retired key 1 stays out of a rotated keyring", %{tmp_dir: tmp_dir} do
    with_scoped_system_env(%{"DATA_ENCRYPTION_KEYS" => "2:new"})

    assert PersistedSecrets.data_encryption_key(tmp_dir) == nil
  end

  test "there is none without a file", %{tmp_dir: tmp_dir} do
    empty = Path.join(tmp_dir, "empty")

    assert PersistedSecrets.secret_key_base(empty) == nil
    assert PersistedSecrets.data_encryption_key(empty) == nil
  end
end
