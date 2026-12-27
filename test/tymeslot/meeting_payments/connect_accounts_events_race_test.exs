defmodule Tymeslot.MeetingPayments.ConnectAccountsEventsRaceTest do
  @moduledoc """
  Two account updates delivered at once, on real connections, staged by
  `Tymeslot.Test.RaceConductor` (see its moduledoc for why the module is
  synchronous and why `on_exit` deletes what it committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :payments
  @moduletag :webhooks
  @moduletag :integration
  @moduletag sync: [:telemetry, :sandbox]

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor

  @account_id "acct_EVENT_RACE"

  setup do
    user =
      RaceConductor.unboxed(fn ->
        user = insert(:user)
        insert(:connect_account, user: user, provider_account_id: @account_id)
        user
      end)

    on_exit(fn ->
      RaceConductor.unboxed(fn ->
        Repo.delete_all(
          from(j in Oban.Job,
            where: fragment("?->>'stripe_account_id'", j.args) == ^@account_id
          )
        )

        Repo.delete_all(
          from(c in ConnectAccountSchema, where: c.provider_account_id == ^@account_id)
        )

        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    RaceConductor.attach_parking()

    %{user: user}
  end

  test "the older of two events cannot be written over the newer one", %{user: user} do
    newer = DateTime.utc_now(:second)
    older = DateTime.add(newer, -5, :second)

    # The older event is held between reading the row and writing it.
    assert {:ok, :ok} =
             RaceConductor.overlapping(
               fn -> ConnectAccounts.apply_account_event(reported(false), older) end,
               &(&1[:source] == "connect_accounts" and String.starts_with?(&1[:query], "SELECT")),
               fn -> ConnectAccounts.apply_account_event(reported(true), newer) end
             )

    assert %{charges_enabled: true, last_account_event_at: ^newer} =
             RaceConductor.unboxed(fn -> ConnectAccountQueries.live_for_user(user.id) end)
  end

  defp reported(charges_enabled) do
    %Account{
      provider: :stripe,
      id: @account_id,
      charges_enabled: charges_enabled,
      payouts_enabled: true,
      details_submitted: true,
      disabled_reason: nil
    }
  end
end
