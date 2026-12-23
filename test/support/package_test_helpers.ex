defmodule Tymeslot.PackageTestHelpers do
  @moduledoc """
  What the suites about packages share: a package type of a host, its dates
  planned as the host plans them, and a booking of it.
  """

  import Tymeslot.Factory, only: [insert: 2]

  alias Tymeslot.BookingSeries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @doc "A 60-minute group type of `host` whose fixed dates are one package, `attrs` overriding."
  @spec package_type(map(), keyword()) :: MeetingTypeSchema.t()
  def package_type(host, attrs \\ []) do
    insert(
      :meeting_type,
      Keyword.merge(
        [
          user: host.user,
          name: "Pottery course",
          duration_minutes: 60,
          max_participants: 3,
          fixed_dates: true,
          series_mode: :package,
          locations: [%LocationOption{id: "online", kind: :custom, label: "Online", position: 0}]
        ],
        attrs
      )
    )
  end

  @doc "10:00 UTC, `days` from today."
  @spec at(integer()) :: DateTime.t()
  def at(days), do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

  @doc "Plans a date of `type` as its host; `opts` as `PlannedSessions.add/4`."
  @spec plan!(MeetingTypeSchema.t(), DateTime.t(), keyword()) :: MeetingSchema.t()
  def plan!(type, starts_at, opts \\ []) do
    {:ok, session} = PlannedSessions.add(type, type.user_id, starts_at, opts)
    session
  end

  @doc "Ada, or whoever `form` names, books `type` as the dates `starts`."
  @spec book_package(MeetingTypeSchema.t(), [DateTime.t()], map()) :: term()
  def book_package(type, starts, form \\ %{}),
    do: book_series(type, %{mode: :package, starts: starts}, form)

  @doc "Ada, or whoever `form` names, books the series `request` of `type`."
  @spec book_series(MeetingTypeSchema.t(), map(), map()) :: term()
  def book_series(type, request, form \\ %{}) do
    BookingSeries.book(
      %{
        duration: type.duration_minutes,
        user_timezone: "Etc/UTC",
        organizer_user_id: type.user_id,
        meeting_type_id: type.id,
        series: request
      },
      Map.merge(%{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""}, form)
    )
  end
end
