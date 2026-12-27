defmodule Tymeslot.Integrations.Calendar.UnreadEventQueries do
  @moduledoc """
  Reads and writes the `unread_events` column of `calendar_integrations`: the
  calendars whose last sync met events it could not read, by calendar id, each
  with the title of one of those events (`""` for one without).

  Each write is one atomic jsonb edit rather than a changeset over the whole
  map, since a sync writes one calendar after another from the integration it
  loaded at the start.
  """

  import Ecto.Query

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  @doc "The calendars of the integration `id` with unread events, each with a title."
  @spec get(pos_integer()) :: %{optional(String.t()) => String.t()}
  def get(id) do
    query = from(ci in CalendarIntegrationSchema, where: ci.id == ^id, select: ci.unread_events)
    Repo.one(query) || %{}
  end

  @doc "Records that `calendar_id` holds unread events, one of them called `title`."
  @spec put(pos_integer(), String.t(), String.t()) :: :ok
  def put(id, calendar_id, title) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id,
        update: [
          set: [
            unread_events:
              fragment(
                "COALESCE(?, '{}'::jsonb) || jsonb_build_object(?::text, ?::text)",
                ci.unread_events,
                ^calendar_id,
                ^title
              )
          ]
        ]
      )

    Repo.update_all(query, [])
    :ok
  end

  @doc "Forgets the unread events of `calendar_id`."
  @spec delete(pos_integer(), String.t()) :: :ok
  def delete(id, calendar_id) do
    query =
      from(ci in CalendarIntegrationSchema,
        where: ci.id == ^id and fragment("jsonb_exists(?, ?)", ci.unread_events, ^calendar_id),
        update: [set: [unread_events: fragment("? - ?::text", ci.unread_events, ^calendar_id)]]
      )

    Repo.update_all(query, [])
    :ok
  end
end
