defmodule TymeslotWeb.Live.Scheduling.Handlers.BookingGuards do
  @moduledoc """
  The abuse gates a public booking submission must clear before it reaches the
  booking domain.

  Booking is unauthenticated and creates records, sends mail and can take
  payment, so it is the most attractive endpoint in the product to abuse. Seven
  independent defences guard it, each covering a gap the others leave:

    * **Honeypot**: a hidden `website` field no human fills in. Checked before
      anything else because it is free, and answered with a *fake success* so a
      bot cannot tell a tripped honeypot from a real booking and adapt.
    * **Time to submit** (`Tymeslot.Security.SubmitTiming`): refuses a submit
      sent faster after the form appeared than a person or an agent reading
      it could, with an error the booker can retry, since a real booker
      refused here must not be told their booking was made. Checked before
      the rate limits and the bot check, so a refusal spends neither.
    * **Duplicate lock**: a per-session flag stopping a double-clicked form
      from creating two meetings.
    * **Per-IP rate limit**: the general flood defence.
    * **Bot check** (ALTCHA or reCAPTCHA): stops scripted submissions that pace
      themselves under the IP limit.
    * **Per-recipient rate limit**: keyed on the attendee's email, this is the
      one that survives an attacker rotating source IPs to bomb a single
      mailbox with confirmation mail. It runs on the *validated* address, so it
      must come after form validation.
    * **Per-host rate limit**: keyed on the organiser, the one limit whose key
      the submitter does not choose, so it caps what a script rotating both
      addresses and attendees can pour onto one host's page. Anyone who can
      book can spend it, so it sits far above any real host's volume, the
      gate here only checks that it has room, and a booking is charged once
      the page accepts it (`charge_host_cap/1`). A refusal is logged as a
      `booking_host_cap_reached` security event. A demo page skips it: its
      organiser is not a user, so there is no account to key the limit on,
      and a demo booking creates nothing and sends nothing.

  The time to submit and the rate limits are skipped for a verified owner
  preview: it creates nothing to limit, and it is the host trying their own
  page. See `preview_submission?/1` for why the weaker `:theme_preview` claim
  does not qualify.

  ## Why they are composed here

  `run/3` applies them in one place and in a fixed order. Spread across a
  caller's `with` chain, a new submission path is one forgotten clause away
  from being unprotected, and the ordering constraints above are invisible.

  Every failure exits through `release_submission/1`. The duplicate lock is
  claimed before the later gates run, so a branch that clears only
  `:submitting` leaves `:submission_processed` set and wedges the form: every
  retry in that session is refused as "already being processed" until the
  booker reloads the page.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.Captcha
  alias Tymeslot.Demo
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.Utils.UrlBuilder
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Live.Scheduling.PreviewMode
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.SubmitClock
  alias TymeslotWeb.Themes.Shared.SecurityFields

  require Logger

  @type socket :: Phoenix.LiveView.Socket.t()
  @type result :: {:ok, socket()} | {:error, socket()}

  @doc """
  Runs every gate that applies once the form itself has validated.

  `sanitized_params` supplies the validated attendee address for the
  per-recipient limit; `raw_params` carries the bot check's token or payload,
  which is not part of the booking form spec and so does not survive
  sanitisation.
  """
  @spec run(socket(), map(), map()) :: result()
  def run(socket, sanitized_params, raw_params) do
    with {:ok, socket} <- check_submit_timing(socket),
         {:ok, socket} <- check_duplicate_submission(socket),
         {:ok, socket} <- check_rate_limit(socket),
         {:ok, socket} <- verify_captcha(socket, raw_params),
         {:ok, socket} <- check_recipient_rate_limit(socket, sanitized_params) do
      check_host_rate_limit(socket)
    end
  end

  @doc """
  Logs the honeypot hit and returns the socket for a simulated success.

  The caller reports success to the bot. Telling it the truth would let it
  discover the field and skip it next time. The socket carries what the
  confirmation step shows a real booker (the submitted name and email, no
  answers), so the caller can move to that step exactly as a real booking
  does.
  """
  @spec handle_honeypot(socket(), map()) :: socket()
  def handle_honeypot(socket, params) do
    SecurityLogger.log_security_event("booking_honeypot_triggered", %{
      ip_address: ClientIP.get(socket),
      user_agent: ClientIP.get_user_agent(socket)
    })

    Logger.info("Honeypot triggered in booking form - simulating success")

    socket
    |> record_blocked(:honeypot)
    |> assign(:submitting, false)
    |> assign(:name, string_param(params, "name"))
    |> assign(:email, string_param(params, "email"))
    |> assign(:custom_fields_snapshot, [])
    |> assign(:custom_field_answers, %{})
    |> assign(:guest_emails, socket.assigns[:guest_emails] || [])
  end

  defp string_param(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) -> String.trim(value)
      _other -> ""
    end
  end

  @doc """
  Counts a submission of the booking form that stopped before the booking
  domain (`Tymeslot.Bookings.Telemetry.submission_blocked/1`), unless it is an
  owner preview or a demo, which create nothing and are not counted.
  """
  @spec record_blocked(socket(), Telemetry.blocked_reason()) :: socket()
  def record_blocked(socket, reason) do
    if real_submission?(socket), do: Telemetry.submission_blocked(reason)
    socket
  end

  @doc """
  Ends an in-flight submission attempt.

  Clears the spinner *and* releases the duplicate-submission lock. Both flags
  must move together; route every non-success exit through here rather than
  assigning them by hand.
  """
  @spec release_submission(socket()) :: socket()
  def release_submission(socket) do
    socket
    |> assign(:submitting, false)
    |> assign(:submission_processed, false)
  end

  defp check_duplicate_submission(socket) do
    if socket.assigns[:submission_processed] do
      Logger.warning("Duplicate submission attempt detected")

      socket =
        socket
        |> record_blocked(:duplicate)
        |> Flash.put_flash(
          :warning,
          dgettext("booking", "Your booking is already being processed. Please wait...")
        )

      {:error, socket}
    else
      socket =
        socket
        |> assign(:submission_processed, true)
        |> assign(:submitting, true)

      {:ok, socket}
    end
  end

  # An owner preview persists nothing — no meeting, no mail, no calendar event
  # — so charging it to the public allowance means an organiser testing their
  # own page locks real visitors out of booking it.
  #
  # Keyed on `:owner_preview`, never `:theme_preview`. Only the former requires
  # a signed, owner-bound token; the latter is a bare `?preview=true` anyone can
  # type, and exempting it would hand every attacker a one-parameter bypass of
  # the limit. An unbacked claim is refused later, but it still costs an
  # outbound reCAPTCHA verification, so it stays rate-limited.
  defp preview_submission?(socket), do: PreviewMode.owner_preview?(socket)

  defp check_submit_timing(socket) do
    cond do
      preview_submission?(socket) -> {:ok, socket}
      SubmitClock.check(socket, :booking) == :ok -> {:ok, socket}
      true -> {:error, submitted_too_fast(socket)}
    end
  end

  defp submitted_too_fast(socket) do
    socket
    |> record_blocked(:too_fast)
    |> release_submission()
    |> Flash.put_flash(:error, SubmitTiming.message())
  end

  defp check_rate_limit(socket) do
    if preview_submission?(socket) do
      {:ok, socket}
    else
      enforce_rate_limit(socket)
    end
  end

  defp enforce_rate_limit(socket) do
    client_ip = ClientIP.get(socket)

    case RateLimiter.check(:booking_submit, client_ip) do
      :ok -> {:ok, socket}
      {:error, :rate_limited, _message} -> {:error, too_many_attempts(socket, :rate_limited)}
    end
  end

  defp check_recipient_rate_limit(socket, %{"email" => email})
       when is_binary(email) and email != "" do
    if preview_submission?(socket) do
      {:ok, socket}
    else
      enforce_recipient_rate_limit(socket, email)
    end
  end

  defp check_recipient_rate_limit(socket, _params), do: {:ok, socket}

  defp enforce_recipient_rate_limit(socket, email) do
    case RateLimiter.check(:booking_recipient, email) do
      :ok ->
        {:ok, socket}

      {:error, :rate_limited, _message} ->
        Logger.warning("Booking recipient rate limit exceeded",
          operation: "booking",
          limit_type: "recipient"
        )

        {:error, too_many_attempts(socket, :recipient_limit)}
    end
  end

  defp check_host_rate_limit(socket) do
    if real_submission?(socket), do: enforce_host_rate_limit(socket), else: {:ok, socket}
  end

  # Only checks that the host's cap has room; `charge_host_cap/1` spends it
  # once the booking is accepted.
  defp enforce_host_rate_limit(socket) do
    host_id = socket.assigns.organizer_user_id

    case RateLimiter.remaining(:booking_host_page, host_id) do
      room when is_integer(room) and room > 0 ->
        {:ok, socket}

      0 ->
        SecurityLogger.log_security_event(
          "booking_host_cap_reached",
          %{
            user_id: host_id,
            ip_address: ClientIP.get(socket),
            user_agent: ClientIP.get_user_agent(socket),
            limit_type: "host_page"
          },
          :warning
        )

        {:error, too_many_attempts(socket, :host_cap)}

      # A page whose organiser is not a user (a pseudo-organiser that
      # `real_submission?/1` does not know) is refused rather than crashing
      # the submit.
      {:error, reason} ->
        Logger.error("Booking host cap could not be read",
          reason: LogFormat.reason(reason),
          limit_type: "host_page"
        )

        {:error, too_many_attempts(socket, :host_cap)}
    end
  end

  @doc """
  Charges a booking the page accepted to its host's cap (`:booking_host_page`).

  The guard in `run/3` only checks that the cap has room, so a submission
  refused afterwards (a slot taken meanwhile, a series no longer free, an
  error) spends nothing. Two submissions racing for the last unit can both
  pass the check; the cap is a backstop, so that overshoot is accepted.
  """
  @spec charge_host_cap(socket()) :: :ok
  def charge_host_cap(socket) do
    if real_submission?(socket) do
      _charged = RateLimiter.consume(:booking_host_page, socket.assigns.organizer_user_id, 1)
    end

    :ok
  end

  # An owner preview and a demo page create nothing and send nothing, so the
  # cap has nothing to protect there and there is nothing to count; a demo's
  # organiser is not a user either.
  defp real_submission?(socket),
    do: not (preview_submission?(socket) or Demo.demo_mode?(socket))

  # Deliberately the same wording for every rate limit: a distinguishable
  # message would tell an attacker which limit they hit and so which axis to
  # vary.
  defp too_many_attempts(socket, reason) do
    socket
    |> record_blocked(reason)
    |> release_submission()
    |> Flash.put_flash(
      :error,
      dgettext("booking", "Too many booking attempts. Please try again later.")
    )
  end

  # From here on the submit has spent its ALTCHA payload, if it carried one,
  # whatever follows.
  defp verify_captcha(socket, raw_params) do
    socket = SecurityFields.captcha_reached(socket, raw_params)

    metadata = %{
      ip: ClientIP.get(socket),
      user_agent: ClientIP.get_user_agent(socket)
    }

    case Captcha.verify(:booking, raw_params, metadata) do
      :ok -> {:ok, socket}
      {:error, reason} -> {:error, socket |> record_blocked(reason) |> captcha_error(reason)}
    end
  end

  defp captcha_error(socket, :captcha_failed) do
    socket
    |> release_submission()
    |> Flash.put_flash(
      :error,
      dgettext("booking", "Security verification failed. Please try again.")
    )
  end

  # Embedded in a website served over plain HTTP, the frame is not a secure
  # context however the booking page itself is served, so the booker is sent
  # to the booking page, where the check can run.
  defp captcha_error(%{assigns: %{embedded: true}} = socket, :captcha_insecure_context) do
    username =
      case socket.assigns[:organizer_profile] do
        %{username: username} -> username
        _none -> nil
      end

    socket
    |> release_submission()
    |> Flash.put_flash(
      :error,
      dgettext(
        "booking",
        "This booking form cannot run its security check here, because the website it is part of does not use a secure (HTTPS) connection. You can book on the booking page itself: %{url}",
        url: UrlBuilder.booking_url(username)
      )
    )
  end

  defp captcha_error(socket, :captcha_insecure_context) do
    socket
    |> release_submission()
    |> Flash.put_flash(
      :error,
      dgettext(
        "booking",
        "Security verification needs a secure (HTTPS) connection, and this page was not loaded over one, so the form cannot be sent. Please let the site owner know."
      )
    )
  end

  defp captcha_error(socket, :captcha_unavailable) do
    socket
    |> release_submission()
    |> Flash.put_flash(
      :error,
      dgettext(
        "booking",
        "Security verification is currently unavailable. This may be caused by JavaScript being disabled, browser privacy extensions (Privacy Badger, uBlock Origin, etc.), or network security policies. Please adjust your settings or contact support if the problem persists."
      )
    )
  end
end
