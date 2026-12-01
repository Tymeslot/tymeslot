defmodule Tymeslot.Integrations.Calendar.EventText do
  @moduledoc """
  The text a booked meeting's calendar event carries, the same in every form
  the booker adds it in: the `.ics` file (`Tymeslot.Integrations.Calendar.IcsGenerator`)
  and the prefilled Google Calendar event
  (`Tymeslot.Integrations.Calendar.GoogleCalendarLink`).

  Strings are rendered in the current Gettext locale; callers set it.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :guest

  alias Tymeslot.CustomFields.AnswerRenderer
  alias Tymeslot.Emails.Shared.BookingRequestLocation
  alias Tymeslot.Payments

  @doc """
  The event's description: the meeting's own description, the organiser's
  and the attendee's messages, the video link, the custom question answers
  and, on the free tier, how the meeting was scheduled. Empty parts are left
  out.
  """
  @spec description(map()) :: String.t()
  def description(meeting_details) do
    parts = [
      Map.get(meeting_details, :description),
      build_organizer_note_section(meeting_details),
      build_attendee_message_section(meeting_details),
      build_video_url_section(meeting_details),
      build_custom_answers_section(meeting_details),
      build_branding_section(meeting_details)
    ]

    parts
    |> Enum.filter(&(&1 && String.trim(&1) != ""))
    |> Enum.join("\n\n")
  end

  # Credited to the organiser by name, as the attendee's message is to the
  # attendee, so the reader of the guest's copy can tell the two apart.
  defp build_organizer_note_section(meeting_details) do
    case Map.get(meeting_details, :organizer_note) do
      note when is_binary(note) and note != "" ->
        "#{dgettext("emails", "Message from %{name}:", name: meeting_details.organizer_name)}\n#{String.trim(note)}"

      _other ->
        nil
    end
  end

  defp build_attendee_message_section(meeting_details) do
    case Map.get(meeting_details, :attendee_message) do
      message when is_binary(message) and message != "" ->
        attendee_label = Map.get(meeting_details, :attendee_name, dgettext("emails", "attendee"))

        "#{dgettext("emails", "Message from %{name}:", name: attendee_label)}\n#{String.trim(message)}"

      _other ->
        nil
    end
  end

  defp build_video_url_section(meeting_details) do
    if url = video_url(meeting_details), do: "#{dgettext("emails", "Video meeting:")} #{url}"
  end

  # The free-tier footer: the description is the one field every calendar
  # client shows, so it is where the event says how it was scheduled. Read the
  # URL first so an instance without one never consults the subscription
  # manager.
  defp build_branding_section(meeting_details) do
    with url when is_binary(url) <- Application.get_env(:tymeslot, :ics_branding_url),
         true <- Payments.show_branding?(Map.get(meeting_details, :organizer_user_id)) do
      dgettext("emails", "Scheduled with %{brand}: %{url}", brand: "Tymeslot", url: url)
    else
      _no_branding -> nil
    end
  end

  @doc """
  The event's location: the named place of a meeting held at one, even when
  it also has a video room, as its emails say; otherwise "Video Call" for a
  meeting with a video link, else whatever location it records, else `""`.
  The video link itself is in the `description/1`.
  """
  @spec location(map()) :: String.t()
  def location(meeting_details) do
    case {place(meeting_details), video_url(meeting_details)} do
      {place, _video_url} when is_binary(place) -> place
      {nil, video_url} when is_binary(video_url) -> dgettext("emails", "Video Call")
      {nil, nil} -> recorded_location(meeting_details)
    end
  end

  @doc """
  The named place of a meeting held in person or at a custom location, or
  `nil` for any other meeting.
  """
  @spec place(map()) :: String.t() | nil
  def place(%{location_type: type, location: location})
      when type in [:in_person, :custom] and is_binary(location) and location != "",
      do: BookingRequestLocation.display(location, type)

  def place(_meeting_details), do: nil

  @doc "The meeting's video link, or `nil` when it has none."
  @spec video_url(map()) :: String.t() | nil
  def video_url(meeting_details) do
    case Map.get(meeting_details, :meeting_url) do
      url when is_binary(url) and url != "" -> url
      _none -> nil
    end
  end

  @doc """
  The location a meeting without a named place or a video link records, as
  displayed, or `""`.
  """
  @spec recorded_location(map()) :: String.t()
  def recorded_location(meeting_details) do
    case Map.get(meeting_details, :location) do
      location when is_binary(location) and location != "" ->
        BookingRequestLocation.display(location, Map.get(meeting_details, :location_type))

      _none ->
        ""
    end
  end

  defp build_custom_answers_section(meeting_details) do
    snap = Map.get(meeting_details, :custom_fields_snapshot)
    ans = Map.get(meeting_details, :custom_field_answers, %{})

    case snap do
      list when is_list(list) and list != [] ->
        Enum.map_join(list, "\n", fn d ->
          label = d["label"]
          value = AnswerRenderer.render(d, Map.get(ans || %{}, d["id"]))
          "#{label}: #{value}"
        end)

      _other ->
        nil
    end
  end
end
