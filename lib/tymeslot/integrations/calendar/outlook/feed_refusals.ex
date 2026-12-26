defmodule Tymeslot.Integrations.Calendar.Outlook.FeedRefusals do
  @moduledoc """
  Which calendars Microsoft refused a sync of an Outlook integration, for
  `ReadRefusal`, whose host is told that their booking page offers no times.

  The page does not read the feeds (`Outlook.CalendarFeed`): it lists each
  calendar live, and Graph can refuse a calendar's delta read while it serves
  that listing. So a refused feed is only a reason to ask for the listing, and
  the answer to that decides.

  A calendar whose reads keep failing is left out of most syncs
  (`CalendarFeed.read_due?/3`), since reading it in full is dear. A listing of
  one day is not, so the calendar recorded as refused is asked for at every
  sync, and one shared again ends its record at the next.
  """

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads

  @typedoc """
  How a sync's read of a feed ended: read, refused, or neither, when it failed
  otherwise or was not made.
  """
  @type outcome :: :read | :refused | :unanswered

  @doc """
  What the sync of `integration` whose feeds ended as `outcomes` learnt of its
  calendars. A refusal is a calendar's own only beside a feed that was read,
  since the account's credentials were accepted there.
  """
  @spec reads(CalendarIntegrationSchema.t(), [{CalendarFeed.t(), outcome()}]) :: Reads.t()
  def reads(integration, outcomes) do
    unread = for {{:calendar, id}, outcome} <- outcomes, outcome != :read, do: {id, outcome}

    if Enum.any?(outcomes, &match?({_feed, :read}, &1)) do
      answers = Enum.group_by(unread, &answer(integration, &1), fn {id, _outcome} -> id end)

      %Reads{refused: answers[:refused] || [], unanswered: answers[:unanswered] || []}
    else
      Reads.unanswered(Enum.map(unread, fn {id, _outcome} -> id end))
    end
  end

  # A calendar that takes no times off the page closes nothing, whatever its
  # listing would answer.
  defp answer(integration, {id, outcome}) do
    cond do
      not ReadRefusal.blocks?(integration, id) -> :blocks_nothing
      outcome == :refused or ReadRefusal.recorded?(integration, id) -> list(integration, id)
      true -> :unanswered
    end
  end

  defp list(integration, id) do
    now = DateTime.utc_now()

    case Config.outlook_calendar_api_module().list_events(
           integration,
           id,
           now,
           DateTime.add(now, 1, :day)
         ) do
      {:ok, _events} -> :read
      {:error, reason, _message} when reason in [:unauthorized, :refused] -> :refused
      {:error, :not_found, _message} -> :gone
      _said_nothing_of_the_calendar -> :unanswered
    end
  end
end
