defmodule Tymeslot.Security.Captcha.SpentChallengeQueries do
  @moduledoc """
  Replay store for ALTCHA challenges, backed by Postgres so it is correct
  across nodes and restarts.

  Key on `challenge.signature`, which our server produced and the HMAC check
  has validated, never on the client's payload or solution: a client can
  re-encode the same payload in different bytes.
  """

  import Ecto.Query, only: [from: 2]

  alias Tymeslot.Clock
  alias Tymeslot.Repo
  alias Tymeslot.Security.Captcha.SpentChallengeSchema

  @doc """
  Records a signature as spent. The primary key makes this the one atomic
  replay check: `{:error, :replayed}` when the signature was already there.
  `expires_at` comes from our own signed parameters; the caller is trusted.
  """
  @spec spend(String.t(), DateTime.t()) :: :ok | {:error, :replayed}
  def spend(signature, %DateTime{} = expires_at) when is_binary(signature) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    row = %{
      signature: signature,
      expires_at: DateTime.truncate(expires_at, :second),
      inserted_at: now
    }

    case Repo.insert_all(SpentChallengeSchema, [row],
           on_conflict: :nothing,
           conflict_target: :signature
         ) do
      {1, _rows} -> :ok
      {0, _rows} -> {:error, :replayed}
    end
  end

  @doc "Deletes rows that expired before the cut-off and returns how many."
  @spec purge_expired(DateTime.t()) :: non_neg_integer()
  def purge_expired(%DateTime{} = cutoff) do
    {count, _rows} =
      Repo.delete_all(from s in SpentChallengeSchema, where: s.expires_at < ^cutoff)

    count
  end
end
