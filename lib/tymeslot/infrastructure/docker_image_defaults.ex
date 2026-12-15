defmodule Tymeslot.Infrastructure.DockerImageDefaults do
  @moduledoc """
  The settings the Docker image supplies for an operator who leaves them out,
  without which `config/runtime.exs` refuses to load or picks a value meant
  for another kind of install.

  They are applied by `config/runtime.exs` rather than exported by the image's
  entrypoint, because every command that loads the configuration needs them: a
  `docker exec` shell running `bin/tymeslot eval` never sees the entrypoint's
  environment.

  They rank below everything an operator can set, so the caller applies them
  after the `.env` files. `ENV` lines in the Dockerfile would win over
  `/app/data/.env` instead. Blank counts as unset, because Compose passes an
  empty `KEY=` line through as an empty string.

  Only the image gets them, which it claims by setting `TYMESLOT_DOCKER_IMAGE`.
  `EMAIL_ADAPTER=test` discards every email: on Cloudron it would keep the mail
  addon from being detected, and a bare release with no email configured has to
  stop instead.
  """

  @marker "TYMESLOT_DOCKER_IMAGE"

  @defaults %{
    "PHX_HOST" => "localhost",
    "DATABASE_POOL_SIZE" => "10",
    "EMAIL_ADAPTER" => "test",
    "EMAIL_FROM_NAME" => "Tymeslot",
    "EMAIL_FROM_ADDRESS" => "hello@localhost"
  }

  @type env :: %{optional(String.t()) => String.t()}

  @doc "The defaults `env` still needs; none outside the Docker image."
  @spec missing(env()) :: env()
  def missing(%{@marker => "true"} = env) do
    Map.filter(@defaults, fn {name, _default} -> blank?(env[name]) end)
  end

  def missing(_env), do: %{}

  defp blank?(nil), do: true
  defp blank?(value), do: String.trim(value) == ""
end
