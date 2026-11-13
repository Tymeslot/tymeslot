defmodule Tymeslot.Test.RecaptchaKeys do
  @moduledoc """
  Sets and clears the two reCAPTCHA key variables for one test, restoring the
  values the shell started with on exit.

  The process environment is global, so a module using these must be
  `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @vars ~w(RECAPTCHA_SITE_KEY RECAPTCHA_SECRET_KEY)

  @doc """
  Restores both key variables to their current values when the test exits.
  Call once before changing either; `put_recaptcha_keys/2` and
  `delete_recaptcha_keys/0` already do.
  """
  @spec preserve_recaptcha_keys() :: :ok
  def preserve_recaptcha_keys do
    originals = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(originals, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  @doc "Sets both keys for the current test."
  @spec put_recaptcha_keys(String.t(), String.t()) :: :ok
  def put_recaptcha_keys(site \\ "test_site_key", secret \\ "test_secret_key") do
    preserve_recaptcha_keys()
    System.put_env("RECAPTCHA_SITE_KEY", site)
    System.put_env("RECAPTCHA_SECRET_KEY", secret)
  end

  @doc "Unsets both keys for the current test."
  @spec delete_recaptcha_keys() :: :ok
  def delete_recaptcha_keys do
    preserve_recaptcha_keys()
    Enum.each(@vars, &System.delete_env/1)
  end
end
