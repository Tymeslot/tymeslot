defmodule Tymeslot.Security.AccountTotals do
  @moduledoc """
  The most of each kind of record one account may hold at once.

  The per-window rate limits slow an account creating records, but over days
  nothing stops it piling them up, and each calendar integration in particular
  is synced in the background for as long as it exists. These totals are the
  backstop: set far above real use, checked by each context's create function
  (every path that creates one, not a single form), and refused with
  `{:error, {:total_reached, kind}}` before anything is written.

  Only what the account still holds counts, so an account that tidies up is
  never locked at its total: archived meeting types, polls that are over
  (confirmed or cancelled), and invitation links that are revoked, expired or
  already booked are left out. Integrations count until they are removed.

  The maximums are read at runtime from `config :tymeslot, :account_totals`,
  one entry per kind; `nil` turns a kind's total off. The count is taken
  outside any lock, so two creates racing for the last place can both pass,
  except for calendar integrations, which are counted under the lock their
  insert takes.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Invitations.InvitationQueries
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.Polls.PollQueries

  @type kind ::
          :meeting_types
          | :open_polls
          | :calendar_integrations
          | :video_integrations
          | :invitations

  @type refusal :: {:total_reached, kind()}

  @doc """
  `:ok` while `user_id` holds fewer of `kind` than its maximum, else
  `{:error, {:total_reached, kind}}`.
  """
  @spec check(kind(), pos_integer()) :: :ok | {:error, refusal()}
  def check(kind, user_id) when is_integer(user_id) do
    case maximum(kind) do
      nil ->
        :ok

      maximum ->
        if count(kind, user_id) < maximum, do: :ok, else: {:error, {:total_reached, kind}}
    end
  end

  @doc "The most of `kind` one account may hold, or nil for no total."
  @spec maximum(kind()) :: pos_integer() | nil
  def maximum(kind), do: :tymeslot |> AppEnv.get_env(:account_totals, []) |> Keyword.get(kind)

  @doc "What the account holder is told when `check/2` refuses."
  @spec message(refusal()) :: String.t()
  def message({:total_reached, kind}), do: message(kind, maximum(kind) || 0)

  defp count(:meeting_types, user_id), do: MeetingTypeQueries.count_unarchived(user_id)
  defp count(:open_polls, user_id), do: PollQueries.count_unfinished_for_user(user_id)

  defp count(:calendar_integrations, user_id),
    do: CalendarIntegrationQueries.count_for_user(user_id)

  defp count(:video_integrations, user_id), do: VideoIntegrationQueries.count_for_user(user_id)

  defp count(:invitations, user_id),
    do: InvitationQueries.count_unused_for_user(user_id, Clock.utc_now())

  defp message(:meeting_types, maximum) do
    dngettext(
      "errors",
      "You have %{count} meeting type, the most one account can have. Archive or delete it to create another.",
      "You have %{count} meeting types, the most one account can have. Archive or delete one to create another.",
      maximum
    )
  end

  defp message(:open_polls, maximum) do
    dngettext(
      "errors",
      "You have %{count} poll open or in draft, the most one account can have. Cancel or delete it to start another.",
      "You have %{count} polls open or in draft, the most one account can have. Cancel or delete one to start another.",
      maximum
    )
  end

  defp message(:calendar_integrations, maximum) do
    dngettext(
      "errors",
      "You have %{count} calendar integration, the most one account can have. Remove it to connect another.",
      "You have %{count} calendar integrations, the most one account can have. Remove one to connect another.",
      maximum
    )
  end

  defp message(:video_integrations, maximum) do
    dngettext(
      "errors",
      "You have %{count} video integration, the most one account can have. Remove it to connect another.",
      "You have %{count} video integrations, the most one account can have. Remove one to connect another.",
      maximum
    )
  end

  defp message(:invitations, maximum) do
    dngettext(
      "errors",
      "You have %{count} unused invitation link, the most one account can have. Revoke it to create another.",
      "You have %{count} unused invitation links, the most one account can have. Revoke one to create another.",
      maximum
    )
  end
end
