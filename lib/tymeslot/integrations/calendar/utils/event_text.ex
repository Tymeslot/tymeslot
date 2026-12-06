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

  alias Tymeslot.AppEnv
  alias Tymeslot.CustomFields.AnswerRenderer
  alias Tymeslot.Emails.Shared.BookingRequestLocation
  alias Tymeslot.Payments

  # Over a byte budget the free text gives way first, in this order, so the
  # video link and the free-tier footer survive whatever the guest typed.
  @trim_order [:organizer_note, :attendee_message, :description, :custom_answers]
  @separator "\n\n"
  @ellipsis "…"

  @doc """
  The event's description: the meeting's own description, the organiser's
  and the attendee's messages, the video link, the custom question answers
  and, on the free tier, how the meeting was scheduled. Empty parts are left
  out.
  """
  @spec description(map()) :: String.t()
  def description(meeting_details), do: meeting_details |> sections() |> join()

  @doc """
  `description/1` within `max_bytes` of UTF-8. Over the budget, the
  organiser's note is cut first, then the attendee's message, the meeting's
  description and the custom answers, each at a character boundary and ending
  in an ellipsis, or left out when nothing of it fits; the video link and the
  footer stay whole.
  """
  @spec description(map(), pos_integer()) :: String.t()
  def description(meeting_details, max_bytes) do
    meeting_details
    |> sections()
    |> fit(max_bytes)
    |> join()
    |> truncate(max_bytes)
  end

  # `{key, heading, body}` in display order. A cut shortens the body and keeps
  # the heading that names its author.
  defp sections(meeting_details) do
    Enum.filter(
      [
        {:description, "", Map.get(meeting_details, :description)},
        build_organizer_note_section(meeting_details),
        build_attendee_message_section(meeting_details),
        {:video_url, "", build_video_url_section(meeting_details)},
        {:custom_answers, "", build_custom_answers_section(meeting_details)},
        {:branding, "", build_branding_section(meeting_details)}
      ],
      fn
        {_key, heading, body} when is_binary(body) -> String.trim(heading <> body) != ""
        _empty -> false
      end
    )
  end

  defp join(sections),
    do: Enum.map_join(sections, @separator, fn {_key, heading, body} -> heading <> body end)

  defp fit(sections, max_bytes) do
    Enum.reduce(@trim_order, sections, fn key, sections ->
      excess = byte_size(join(sections)) - max_bytes

      case List.keyfind(sections, key, 0) do
        {^key, heading, body} when excess > 0 ->
          case truncate(body, byte_size(body) - excess) do
            "" -> List.keydelete(sections, key, 0)
            body -> List.keyreplace(sections, key, 0, {key, heading, body})
          end

        _fits_or_absent ->
          sections
      end
    end)
  end

  # Cut at a character boundary to fit `max_bytes` with the ellipsis, or `""`
  # when not one character fits.
  defp truncate(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate(text, max_bytes) do
    budget = max_bytes - byte_size(@ellipsis)

    kept =
      text
      |> String.graphemes()
      |> Enum.reduce_while({[], 0}, fn grapheme, {kept, size} ->
        size = size + byte_size(grapheme)
        if size > budget, do: {:halt, {kept, size}}, else: {:cont, {[grapheme | kept], size}}
      end)
      |> elem(0)
      |> Enum.reverse()
      |> Enum.join()
      |> String.trim_trailing()

    if kept == "", do: "", else: kept <> @ellipsis
  end

  # Credited to the organiser by name, as the attendee's message is to the
  # attendee, so the reader of the guest's copy can tell the two apart.
  defp build_organizer_note_section(meeting_details) do
    case Map.get(meeting_details, :organizer_note) do
      note when is_binary(note) and note != "" ->
        {:organizer_note,
         dgettext("emails", "Message from %{name}:", name: meeting_details.organizer_name) <> "\n",
         String.trim(note)}

      _other ->
        nil
    end
  end

  defp build_attendee_message_section(meeting_details) do
    case Map.get(meeting_details, :attendee_message) do
      message when is_binary(message) and message != "" ->
        attendee_label = Map.get(meeting_details, :attendee_name, dgettext("emails", "attendee"))

        {:attendee_message,
         dgettext("emails", "Message from %{name}:", name: attendee_label) <> "\n",
         String.trim(message)}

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
    with url when is_binary(url) <- AppEnv.get_env(:tymeslot, :ics_branding_url),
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
