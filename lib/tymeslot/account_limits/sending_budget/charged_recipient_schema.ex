defmodule Tymeslot.AccountLimits.SendingBudget.ChargedRecipientSchema do
  @moduledoc """
  An address an account has been charged to email about a calendar event
  (`Tymeslot.AccountLimits.SendingBudget`).

  Neither is stored in clear: the address is kept as the SHA-256 hash of its
  trimmed, lower-cased form, and the event as the hash of its uid. A hash is
  not a secret, though: anyone holding the table can check whether a known
  address was charged, by hashing it the same way.
  """
  use Ecto.Schema

  alias Tymeslot.Auth.UserSchema

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          event_hash: binary() | nil,
          address_hash: binary() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "sending_budget_recipients" do
    field(:event_hash, :binary)
    field(:address_hash, :binary)

    belongs_to(:user, UserSchema)

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc "How an address, already trimmed and lower-cased, is stored."
  @spec address_hash(String.t()) :: binary()
  def address_hash(address) when is_binary(address), do: :crypto.hash(:sha256, address)

  @doc "How an event's uid is stored; nil for an event with no uid, which is never recorded."
  @spec event_hash(String.t() | nil) :: binary() | nil
  def event_hash(uid) when is_binary(uid) and uid != "", do: :crypto.hash(:sha256, uid)
  def event_hash(_no_uid), do: nil
end
