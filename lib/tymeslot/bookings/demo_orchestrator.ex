defmodule Tymeslot.Bookings.DemoOrchestrator do
  @moduledoc """
  Demo version of the booking orchestrator that simulates booking creation
  without any real side effects.

  This orchestrator:
  - Returns realistic meeting data
  - Doesn't create database records
  - Doesn't send emails
  - Doesn't create calendar events
  - Doesn't create video rooms
  - Gives the meeting no reschedule or cancel link, since there is no stored
    meeting for one to open

  A submission with a `meeting_params[:series]` is answered as a booked series,
  `{:ok, %{series: series, meetings: meetings}}`, with every session the real
  booking would make. Neither the series nor its sessions carry a uid, which
  is what the booking page builds their manage links from.

  ## Mock status contract

  The mock meeting's `status` mirrors what a real submission would produce:
  `:awaiting_approval` when `meeting_params[:requires_approval]` is true,
  `:confirmed` otherwise. Callers previewing a real, approval-gated meeting
  type must set that flag (`Tymeslot.Meetings.Approval.required?/1` on the
  meeting type) rather than relying on a default, so the previewed status
  matches the type actually being previewed.
  """

  @behaviour Tymeslot.Bookings.Submitter

  use Gettext, backend: TymeslotWeb.Gettext
  # A booking form's submission enters here when the booking is simulated, so
  # the form's errors are the booker's. The mock meeting's title is the
  # organiser's, in the organiser's language, as a real meeting's is: only the
  # organiser's views show a meeting's title, while the booker's confirmation
  # names the meeting type.
  use TymeslotWeb.Gettext.Audience, [:guest, host_functions: [demo_meeting_title: 2]]

  alias Ecto.UUID
  alias Tymeslot.AppEnv
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.Bookings.Submitter
  alias Tymeslot.Bookings.Validation
  alias Tymeslot.BookingSeries.Plan
  alias Tymeslot.Clock
  alias Tymeslot.Demo
  alias Tymeslot.Emails.RecipientLocale
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  require Logger

  @typedoc """
  The meeting the demo orchestrator returns: a plain map with the fields of a
  stored meeting that the booking page reads.
  """
  @type meeting :: map()

  @typedoc "Parameters for `submit_booking/2`."
  @type booking_submission_params :: %{
          optional(:form_data) => %{String.t() => term()},
          optional(:meeting_params) => map()
        }

  @doc """
  Simulates booking submission for demo mode.

  Returns a mock meeting that looks real but isn't persisted, or for a series
  its mock sessions.
  """
  @impl Submitter
  @spec submit_booking(booking_submission_params(), keyword()) ::
          {:ok, meeting() | %{series: map(), meetings: [meeting()]}} | {:error, term()}
  def submit_booking(params, opts \\ []) do
    Logger.info("Demo mode: Simulating booking submission")

    rng = Keyword.get(opts, :rng, &:rand.uniform/1)

    with {:ok, normalized_params} <- normalize_params(params),
         {:ok, start_time} <- parse_start_time(normalized_params[:meeting_params]),
         {:ok, organizer} <- fetch_organizer(normalized_params.organizer_user_id),
         {:ok, booked} <- simulate(normalized_params, organizer, start_time, rng) do
      Logger.info("Demo mode: Successfully created mock booking")
      {:ok, booked}
    end
  end

  defp normalize_params(params) do
    meeting_params = params[:meeting_params] || %{}
    organizer_user_id = meeting_params[:organizer_user_id]
    duration = normalize_duration(meeting_params[:duration])

    cond do
      not is_integer(organizer_user_id) ->
        {:error, :invalid_params}

      not (is_integer(duration) and duration > 0 and duration <= 24 * 60) ->
        {:error, :invalid_duration}

      true ->
        normalized = %{
          form_data: params[:form_data] || %{},
          meeting_params: Map.put(meeting_params, :duration, duration),
          organizer_user_id: organizer_user_id
        }

        {:ok, normalized}
    end
  end

  # Normalize supported duration formats to integer minutes.
  # Accepts integers, numeric strings, and strings like "30min"/"30 m"/"30m".
  defp normalize_duration(duration) when is_integer(duration), do: duration

  defp normalize_duration(duration) when is_binary(duration) do
    trimmed = String.trim(duration)

    with {int, rest} <- Integer.parse(trimmed),
         true <- suffix_valid?(String.trim_leading(rest)) do
      int
    else
      _other ->
        case Regex.run(~r/^(\d+)\s*m(in)?$/i, trimmed) do
          [_match, digits | _rest] -> String.to_integer(digits)
          _other -> nil
        end
    end
  end

  defp normalize_duration(_other), do: nil

  defp suffix_valid?(""), do: true
  defp suffix_valid?(suffix), do: String.match?(suffix, ~r/^m(in)?$/i)

  # Parse the slot via the shared booking validation so the simulated start time
  # matches exactly how the real orchestrator interprets it. The booking flow's
  # slot values aren't always plain ISO `HH:MM`, so a naive parse would reject
  # real slots.
  defp parse_start_time(%{date: date, time: time, user_timezone: tz} = meeting_params) do
    case Validation.parse_meeting_times(date, time, meeting_params[:duration], tz) do
      {:ok, {start_datetime, _end_datetime}} -> {:ok, start_datetime}
      _error -> {:error, :invalid_datetime}
    end
  end

  defp parse_start_time(_other), do: {:error, :invalid_datetime}

  # Read through the Demo provider, as a demo organiser is not in the database.
  defp fetch_organizer(user_id) do
    case Demo.get_user_by_id(user_id) do
      nil -> {:error, :organizer_not_found}
      user -> {:ok, %{user | profile: Demo.get_profile_by_user_id(user.id)}}
    end
  end

  defp simulate(%{meeting_params: %{series: request}} = params, organizer, _start_time, rng)
       when is_map(request) do
    with {:ok, planned} <- planned_sessions(params, request) do
      in_series = %{uid: nil, series_id: UUID.generate()}

      sessions =
        Enum.map(planned, &Map.merge(mock_meeting(params, organizer, &1, rng), in_series))

      {:ok, %{series: %{uid: nil, mode: request[:mode]}, meetings: sessions}}
    end
  end

  defp simulate(params, organizer, start_time, rng) do
    end_time = DateTime.add(start_time, params.meeting_params.duration, :minute)
    {:ok, mock_meeting(params, organizer, %{start: start_time, end: end_time}, rng)}
  end

  # Only a stored meeting type offers a series, so it is read from the
  # database, and planned as the real booking plans it.
  defp planned_sessions(%{meeting_params: meeting_params, organizer_user_id: user_id}, request) do
    with type_id when is_integer(type_id) <- meeting_params[:meeting_type_id],
         %MeetingTypeSchema{} = type <- MeetingTypes.get_meeting_type(type_id, user_id),
         {:ok, plan} <- Plan.for_request(type, request, duration_minutes: meeting_params.duration) do
      {:ok, plan.sessions}
    else
      {:error, reason} -> {:error, Errors.classify_error(reason)}
      _no_type -> {:error, :series_not_offered}
    end
  end

  defp mock_meeting(params, organizer, %{start: start_time, end: end_time}, rng) do
    %{meeting_params: meeting_params, form_data: form_data} = params
    now = Clock.utc_now()

    meeting =
      form_data
      |> build_demo_meeting_attributes(meeting_params, organizer, start_time, end_time)
      |> Map.merge(%{
        id: rng.(99_999),
        organizer_user_id: params.organizer_user_id,
        meeting_type_id: meeting_params[:meeting_type_id],
        meeting_url: generate_demo_meeting_url(rng),
        organizer_meeting_url: generate_demo_meeting_url(rng),
        status: mock_status(meeting_params),
        inserted_at: now,
        updated_at: now
      })

    # Log what would have happened in production
    Logger.info("Demo mode: Would have created meeting", meeting_uid: meeting.uid)

    Logger.info("Demo mode: Would have sent confirmation email")
    Logger.info("Demo mode: Would have created calendar event")
    Logger.info("Demo mode: Would have created video room")

    meeting
  end

  # The owner-preview caller passes the previewed meeting type's real gate
  # setting through `meeting_params[:requires_approval]` (computed with
  # `Tymeslot.Meetings.Approval.required?/1`, since demo meeting types can be
  # plain maps with no such key). A gated type mocks the same status a real
  # submission would land on, so a host previewing their own approval-gated
  # page sees the request flow rather than a false :confirmed.
  defp mock_status(meeting_params) do
    if meeting_params[:requires_approval], do: :awaiting_approval, else: :confirmed
  end

  defp generate_demo_meeting_url(rng) do
    # Generate a realistic-looking demo meeting URL
    meeting_id = to_string(rng.(999_999_999))
    domain = AppEnv.get_env(:tymeslot, :email)[:domain] || "tymeslot.app"
    "https://demo.#{domain}/meeting/#{meeting_id}"
  end

  # Rendered in the organiser's language, as `Tymeslot.Bookings.Policy` does
  # for a real booking's title.
  defp demo_meeting_title(organizer, attendee_name) do
    RecipientLocale.with_user_locale(organizer, fn ->
      dgettext("emails_host", "Meeting with %{name}", name: attendee_name)
    end)
  end

  defp build_demo_meeting_attributes(
         validated_data,
         meeting_params,
         organizer,
         start_time,
         end_time
       ) do
    uid = UUID.generate()

    %{
      uid: uid,
      title: demo_meeting_title(organizer, validated_data["name"]),
      summary: "#{meeting_params.duration}-minute meeting scheduled via Tymeslot",
      start_time: start_time,
      end_time: end_time,
      duration: meeting_params.duration,
      timezone: meeting_params.user_timezone,
      organizer_name: get_organizer_name(organizer),
      organizer_email: organizer.email,
      attendee_name: validated_data["name"],
      attendee_email: validated_data["email"],
      attendee_phone: validated_data["phone"],
      attendee_company: validated_data["company"],
      attendee_message: validated_data["message"],
      location: "Online Meeting",
      reschedule_url: nil,
      cancel_url: nil
    }
  end

  defp get_organizer_name(user) do
    if user.profile do
      user.profile.full_name || user.email
    else
      user.email
    end
  end
end
