defmodule Tymeslot.Infrastructure.PersistedSecrets do
  @moduledoc """
  Resolves the application secrets in `config/runtime.exs`: from the environment,
  or else from the files the Docker image's entrypoint keeps on the data volume.

  With no `SECRET_KEY_BASE` set, `start-docker.sh` generates one on an
  install's first start, with a data encryption key if there is none, and hands
  them to the server it launches. A command run later through `docker exec` (`bin/tymeslot eval`)
  loads the same configuration without the entrypoint's environment, so it has
  to find them here. This module only reads; the entrypoint alone decides when
  a secret may be generated.

  The environment wins, `.env` values included: `runtime.exs` loads those
  first. Blank counts as unset, because Compose passes an empty `KEY=` line
  through as an empty string.
  """

  alias Tymeslot.AppEnv

  @data_dir "/app/data"

  @doc "The secret key base, or nil when neither the environment nor the volume has one."
  @spec secret_key_base(Path.t()) :: String.t() | nil
  def secret_key_base(data_dir \\ @data_dir) do
    from_env("SECRET_KEY_BASE") || from_file(data_dir, ".secret_key_base")
  end

  @doc """
  Key 1 of the data encryption keyring, or nil when there is none.

  The kept key is left out when `DATA_ENCRYPTION_KEYS` is set: that list names
  every key in use, and once a rotation has retired key 1 it must stay retired.
  """
  @spec data_encryption_key(Path.t()) :: String.t() | nil
  def data_encryption_key(data_dir \\ @data_dir) do
    cond do
      key = from_env("DATA_ENCRYPTION_KEY") -> key
      from_env("DATA_ENCRYPTION_KEYS") -> nil
      true -> from_file(data_dir, ".data_encryption_key")
    end
  end

  defp from_env(name), do: name |> AppEnv.get_system_env() |> presence()

  defp from_file(data_dir, name) do
    case File.read(Path.join(data_dir, name)) do
      {:ok, contents} -> presence(contents)
      {:error, _reason} -> nil
    end
  end

  defp presence(nil), do: nil
  defp presence(value), do: if(String.trim(value) == "", do: nil, else: value)
end
