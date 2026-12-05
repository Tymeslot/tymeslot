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
  alias Tymeslot.Bookings.Submitter
  alias Tymeslot.Bookings.Validation
  alias Tymeslot.Clock
  alias Tymeslot.Demo
  alias Tymeslot.Emails.RecipientLocale

  require Logger

  @typedoc """
  Minimal meeting map returned by the demo orchestrator.

  This is intentionally untyped because it is a simulated Ecto struct literal
  (`%{__struct__: Tymeslot.Bookings.Meeting, ...}`) whose shape mirrors the real
  schema at runtime rather than being a proper struct type.
  """
  @type meeting :: map()

  @typedoc "Parameters for `submit_booking/2`."
  @type booking_submission_params :: %{
          optional(:form_data) => %{String.t() => term()},
          optional(:meeting_params) => map()
        }

  @doc """
  Simulates booking submission for demo mode.

  Returns a mock meeting struct that looks real but isn't persisted.
  """
  @impl Submitter
  @spec submit_booking(booking_submission_params(), keyword()) ::
          {:ok, meeting()} | {:error, term()}
  def submit_booking(params, opts \\ []) do
    Logger.info("Demo mode: Simulating booking submission")

    rng = Keyword.get(opts, :rng, &:rand.uniform/1)

    with {:ok, normalized_params} <- normalize_params(params),
         {:ok, start_time} <- parse_start_time(normalized_params[:meeting_params]),
         {:ok, mock_meeting} <-
           create_mock_meeting(
             normalized_params,
             normalized_params[:form_data],
             start_time,
             rng,
             opts
           ) do
      Logger.info("Demo mode: Successfully created mock booking")
      {:ok, mock_meeting}
    else
      {:error, _reason} = err -> err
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

  defp create_mock_meeting(params, validated_data, start_time, rng, _opts) do
    %{
      meeting_params: meeting_params,
      organizer_user_id: organizer_user_id
    } = params

    # Compute times
    duration = meeting_params.duration
    end_time = DateTime.add(start_time, duration * 60, :second)

    # Get organizer info with profile via Demo provider to avoid database dependency for demo users
    organizer =
      case Demo.get_user_by_id(organizer_user_id) do
        nil ->
          nil

        user ->
          case Demo.get_profile_by_user_id(user.id) do
            nil -> %{user | profile: nil}
            profile -> %{user | profile: profile}
          end
      end

    if is_nil(organizer) do
      {:error, :organizer_not_found}
    else
      # Build meeting attributes manually for demo
      attrs =
        build_demo_meeting_attributes(
          validated_data,
          meeting_params,
          organizer,
          start_time,
          end_time
        )

      # Create a mock meeting struct that looks real
      mock_meeting = %{
        __struct__: Tymeslot.Bookings.Meeting,
        id: rng.(99_999),
        uid: attrs.uid,
        title: attrs.title,
        summary: attrs.summary,
        start_time: attrs.start_time,
        end_time: attrs.end_time,
        duration: attrs.duration,
        timezone: attrs.timezone,
        organizer_user_id: organizer_user_id,
        organizer_name: attrs.organizer_name,
        organizer_email: attrs.organizer_email,
        attendee_name: attrs.attendee_name,
        attendee_email: attrs.attendee_email,
        attendee_phone: attrs.attendee_phone,
        attendee_company: attrs.attendee_company,
        attendee_message: attrs.attendee_message,
        location: attrs.location,
        meeting_url: generate_demo_meeting_url(rng),
        organizer_meeting_url: generate_demo_meeting_url(rng),
        reschedule_url: attrs.reschedule_url,
        cancel_url: attrs.cancel_url,
        status: mock_status(meeting_params),
        inserted_at: Clock.utc_now(),
        updated_at: Clock.utc_now()
      }

      # Log what would have happened in production
      Logger.info("Demo mode: Would have created meeting", meeting_uid: mock_meeting.uid)

      Logger.info("Demo mode: Would have sent confirmation email",
        attendee_email: mock_meeting.attendee_email
      )

      Logger.info("Demo mode: Would have created calendar event")
      Logger.info("Demo mode: Would have created video room")

      {:ok, mock_meeting}
    end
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
