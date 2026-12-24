defmodule Tymeslot.Security.SubmitTiming do
  @moduledoc """
  The time-to-submit check every public form carries beside the honeypot
  (`Tymeslot.Security.Honeypot`): how long the form was on screen before it
  was sent.

  A script submits a form the moment it renders. A person, even one whose
  browser fills the form in, takes longer than the minimum, and so does an
  agent operating the page, which has to read it first. The minimum
  (`min_ms/0`, one second unless configured) is deliberately short: the check
  is there to stop scripts, never to slow down anyone who reads the form.

  The clock is kept on the server. A form's LiveView takes `start/0` when the
  form appears and hands it back to `check/3` at submit
  (`TymeslotWeb.Live.Shared.SubmitClock` does both), so nothing travels to the
  browser to be forged or replayed. A form with no start time is not timed:
  a missing reading must never cost a visitor their submission.

  A refusal is answered with `message/0`, an error the visitor can act on by
  sending again, never with the fake success the honeypot gives: whoever is
  refused here may be a person, and a faked success would lose their
  booking or sign-up without a word. Each refusal is logged as a
  `<form>_submitted_too_fast` security event.

  Configured as `config :tymeslot, Tymeslot.Security.SubmitTiming, min_ms: 1_000`;
  `0` turns the check off.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.Security.SecurityLogger

  @default_min_ms 1_000

  @typedoc "The public form being submitted, which names its security event."
  @type form :: :booking | :signup | :poll_register | :contact

  @typedoc "The submitting client, as the form's other security events log it."
  @type metadata :: %{
          optional(:ip_address) => String.t() | nil,
          optional(:user_agent) => String.t() | nil
        }

  @doc "The reading to keep when a form appears, for `check/3` at its submit."
  @spec start() :: integer()
  def start, do: Clock.monotonic_ms()

  @doc """
  Whether a submit came long enough after its form appeared.

  `shown_at` is the form's `start/0` reading, or `nil` for a form that never
  took one, which passes.
  """
  @spec check(form(), integer() | nil, metadata()) :: :ok | {:error, :too_fast}
  def check(form, shown_at, metadata) when is_integer(shown_at) do
    min_ms = min_ms()
    elapsed = elapsed_ms(shown_at)

    if min_ms > 0 and elapsed < min_ms do
      SecurityLogger.log_security_event(
        "#{form}_submitted_too_fast",
        %{
          ip_address: metadata[:ip_address],
          user_agent: metadata[:user_agent],
          additional_data: %{elapsed_ms: elapsed}
        },
        :warning
      )

      {:error, :too_fast}
    else
      :ok
    end
  end

  def check(_form, nil, _metadata), do: :ok

  @doc """
  Milliseconds since the `start/0` reading `shown_at`, or `nil` for a form that
  never took one.
  """
  @spec elapsed_ms(integer() | nil) :: integer() | nil
  def elapsed_ms(nil), do: nil
  def elapsed_ms(shown_at) when is_integer(shown_at), do: start() - shown_at

  @doc "What a refused visitor is told: sending the form again goes through."
  @spec message() :: String.t()
  def message do
    dgettext(
      "errors",
      "The form was sent a moment too soon after it opened. Please check your details and send it again."
    )
  end

  @doc "The shortest time, in milliseconds, a form must be on screen; `0` is off."
  @spec min_ms() :: non_neg_integer()
  def min_ms do
    :tymeslot
    |> AppEnv.get_env(__MODULE__, [])
    |> Keyword.get(:min_ms, @default_min_ms)
  end
end
