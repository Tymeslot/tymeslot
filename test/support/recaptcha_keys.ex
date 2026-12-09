defmodule Tymeslot.Test.RecaptchaKeys do
  @moduledoc """
  Sets and clears the two reCAPTCHA key variables, and the booking toggle's
  variables, for the calling test alone
  (`Tymeslot.ConfigTestHelpers.with_scoped_system_env/1`), so a module using
  these may be `async: true`. The override hides a later `System.put_env/2` of
  the same variable.
  """

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_system_env: 1]

  @doc "Sets both keys for the current test."
  @spec put_recaptcha_keys(String.t(), String.t()) :: :ok
  def put_recaptcha_keys(site \\ "test_site_key", secret \\ "test_secret_key") do
    with_scoped_system_env(%{"RECAPTCHA_SITE_KEY" => site, "RECAPTCHA_SECRET_KEY" => secret})
  end

  @doc "Unsets both keys for the current test."
  @spec delete_recaptcha_keys() :: :ok
  def delete_recaptcha_keys do
    with_scoped_system_env(%{"RECAPTCHA_SITE_KEY" => nil, "RECAPTCHA_SECRET_KEY" => nil})
  end

  @doc """
  Sets the booking toggle's variable `var` (`CAPTCHA_BOOKING_ENABLED`, or the
  deprecated `RECAPTCHA_BOOKING_ENABLED`) to `"true"` for the current test,
  with the other one unset.
  """
  @spec put_booking_toggle_var(String.t()) :: :ok
  def put_booking_toggle_var(var)
      when var in ~w(CAPTCHA_BOOKING_ENABLED RECAPTCHA_BOOKING_ENABLED) do
    unset = %{"CAPTCHA_BOOKING_ENABLED" => nil, "RECAPTCHA_BOOKING_ENABLED" => nil}
    with_scoped_system_env(%{unset | var => "true"})
  end
end
