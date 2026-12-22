defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSending.Outcomes do
  @moduledoc """
  What the owner is told once a change to their sending identity is done, in
  the words of the method they use. Failures are `ErrorMessages`.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.EmailSending.Settings

  @doc "The inline notice beside an identity whose test has just passed."
  @spec tested() :: String.t()
  def tested do
    dgettext(
      "dashboard_email_sending",
      "The SMTP server accepted the test and your sending identity is now active. Acceptance does not confirm inbox delivery."
    )
  end

  @doc "The connected account is switched on again."
  @spec switched_on() :: String.t()
  def switched_on,
    do: dgettext("dashboard_email_sending", "Scheduling emails use your Microsoft account.")

  @doc "The identity is switched off; `available?` is whether it could be switched on again."
  @spec switched_off(Settings.t(), boolean()) :: String.t()
  def switched_off(_settings, true = _available?),
    do: dgettext("dashboard_email_sending", "Scheduling emails now use the platform sender.")

  def switched_off(%Settings{method: :microsoft}, false = _available?) do
    dgettext(
      "dashboard_email_sending",
      "Your Microsoft account is switched off and stays off if sending through it becomes available again."
    )
  end

  def switched_off(_settings, false = _available?) do
    dgettext(
      "dashboard_email_sending",
      "The saved SMTP identity is switched off and stays off if sending from your own server becomes available again."
    )
  end

  @doc "The identity is deleted."
  @spec deleted(Settings.t() | nil) :: String.t()
  def deleted(%Settings{method: :microsoft}) do
    dgettext(
      "dashboard_email_sending",
      "Your Microsoft account was disconnected and Tymeslot deleted its access."
    )
  end

  def deleted(_settings) do
    dgettext("dashboard_email_sending", "The saved SMTP identity and credentials were deleted.")
  end
end
