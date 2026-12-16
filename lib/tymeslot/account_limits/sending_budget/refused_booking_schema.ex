defmodule Tymeslot.AccountLimits.SendingBudget.RefusedBookingSchema do
  @moduledoc """
  The bookings on an account's pages that its sending budget refused
  (`Tymeslot.AccountLimits.SendingBudget.RefusedBookings`): how many since the
  owner last dismissed the notice about them, when the latest was, and when
  the owner was last emailed about them. One row per account.
  """
  use Ecto.Schema

  alias Tymeslot.Auth.UserSchema

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          refused_count: non_neg_integer(),
          last_refused_at: DateTime.t() | nil,
          notified_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "sending_budget_refused_bookings" do
    field(:refused_count, :integer, default: 0)
    field(:last_refused_at, :utc_datetime)
    field(:notified_at, :utc_datetime)

    belongs_to(:user, UserSchema)

    timestamps(type: :utc_datetime)
  end
end
