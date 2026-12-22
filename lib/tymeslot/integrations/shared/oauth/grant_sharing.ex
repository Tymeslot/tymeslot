defmodule Tymeslot.Integrations.Shared.OAuth.GrantSharing do
  @moduledoc """
  Whether anything else in Tymeslot still relies on the provider-side grant
  an integration or a sending account holds, so that removing one does not
  revoke it: `shared?/1` when a whole Tymeslot account goes, and
  `held_elsewhere?/1` when its owner stays.

  A provider's revoke ends more than the one row's tokens. Google's ends the
  whole grant the Google account gave this app, and Google Calendar,
  Google Meet and sending email connect through the same app, so a revoke from
  any of them cuts off every Tymeslot account on that Google account, whichever
  it connected. Zoom's removes the app's authorisation for the Zoom user, and
  Zoom's deauthorisation webhook that follows would then disconnect every
  Tymeslot account linked to it.

  The external account is recognised by `provider_account_id`: Google's
  `sub`, Zoom's user id. A row that never recorded one cannot be matched to
  anyone else's, so it reads as not shared.
  """

  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries

  # Every place a provider's grant can be held, by the provider of the row
  # being cleaned up.
  @google_holders [calendar: "google", video: "google_meet", sending: :google]
  @holders %{
    "google" => @google_holders,
    "google_meet" => @google_holders,
    "zoom" => [video: "zoom"]
  }

  @type holder :: %{
          :provider => String.t(),
          :provider_account_id => String.t() | nil,
          :user_id => integer(),
          optional(atom()) => term()
        }

  @doc """
  Whether a user other than the integration's owner holds a token on the
  same external account, through any integration sharing its grant.
  """
  @spec shared?(holder()) :: boolean()
  def shared?(%{provider: provider, provider_account_id: account_id, user_id: user_id})
      when is_binary(account_id) and account_id != "" do
    @holders
    |> Map.get(provider, [])
    |> Enum.any?(fn {table, holder} ->
      held_by_other_user?(table, holder, account_id, user_id)
    end)
  end

  def shared?(_no_account), do: false

  @doc """
  Whether a sending account's grant is held by anything but the sending
  account itself: the calendars and video of any user, its owner's included,
  or another user's sending account.

  The owner's own calendars and video that never recorded their external
  account count too: they may be on this one, and a revoke would disconnect
  them without a word.
  """
  @spec held_elsewhere?(holder()) :: boolean()
  def held_elsewhere?(
        %{provider: provider, provider_account_id: account_id, user_id: user_id} = holder
      ) do
    shared?(holder) or
      @holders
      |> Map.get(provider, [])
      |> Enum.any?(fn {table, holder} -> held_by_owner?(table, holder, account_id, user_id) end)
  end

  defp held_by_other_user?(:calendar, provider, account_id, user_id),
    do: CalendarIntegrationQueries.account_held_by_other_user?(provider, account_id, user_id)

  defp held_by_other_user?(:video, provider, account_id, user_id),
    do: VideoIntegrationQueries.account_held_by_other_user?(provider, account_id, user_id)

  defp held_by_other_user?(:sending, method, account_id, user_id),
    do: SendingIdentityQueries.account_held_by_other_user?(method, account_id, user_id)

  defp held_by_owner?(:calendar, provider, account_id, user_id),
    do: CalendarIntegrationQueries.account_held_by_owner?(provider, account_id, user_id)

  defp held_by_owner?(:video, provider, account_id, user_id),
    do: VideoIntegrationQueries.account_held_by_owner?(provider, account_id, user_id)

  # The account being removed, as a user has only one.
  defp held_by_owner?(:sending, _method, _account_id, _user_id), do: false
end
