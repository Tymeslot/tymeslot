defmodule Tymeslot.ChangesetValidators.URL do
  @moduledoc """
  Shared Ecto changeset URL validator used across schemas.

  Delegates to `Tymeslot.Security.UrlValidation.validate_http_url/2` so that
  every changeset-validated URL gets the same SSRF protection, length checks,
  and protocol blocking. Length limit comes from `Validation.Constraints`.
  """

  import Ecto.Changeset

  alias Tymeslot.Security.{SsrfGuard, UrlValidation}
  alias Tymeslot.Validation.Constraints

  @spec validate_url(Ecto.Changeset.t(), atom(), keyword()) :: Ecto.Changeset.t()
  def validate_url(changeset, field, validation_opts) do
    validate_change(changeset, field, fn ^field, value ->
      opts =
        Keyword.merge(
          [max_length: Constraints.url_max_length()],
          validation_opts
        )

      case UrlValidation.validate_http_url(value, opts) do
        :ok -> []
        {:error, message} -> [{field, message}]
      end
    end)
  end

  @doc """
  Refuses a changed integration address whose port `SsrfGuard.validate_port/2`
  does not allow, with `guard_opts` passed through (`allow_private:`).

  Only a move to another host or port is checked, against the address the row
  holds (`saved:`), so a row saved on another port before the rule can still
  be updated in every other respect, its path included.
  """
  @spec validate_port(Ecto.Changeset.t(), atom(), keyword()) :: Ecto.Changeset.t()
  def validate_port(changeset, field, guard_opts) do
    saved = Map.get(changeset.data, field)

    validate_change(changeset, field, fn ^field, value ->
      case SsrfGuard.validate_port(value, Keyword.put(guard_opts, :saved, saved)) do
        :ok -> []
        {:error, message} -> [{field, message}]
      end
    end)
  end
end
