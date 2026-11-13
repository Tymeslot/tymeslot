defmodule Tymeslot.Test.CaptchaTestHelpers do
  @moduledoc """
  Puts a test's booking page under one bot-protection provider and builds
  what a visitor's browser would send for it.

  `use_provider/2` changes global configuration and the process environment,
  so a module using it must be `async: false`. The reCAPTCHA expectations go
  through Mox, so the module also calls `Mox.set_mox_from_context/1` (global
  mode, as the LiveView process is not the test process).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Mox, only: [expect: 3]

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.Security.RecaptchaHelpers
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.Test.RecaptchaKeys

  @type provider :: :none | :recaptcha | :altcha

  @fallback_hostname "localhost"

  @doc """
  Sets the captcha provider and its toggles for the current test, and for
  `:recaptcha` the two key variables, restoring all of it on exit.

  Options: `:booking_enabled` (default `true`), `:signup_enabled` (default
  `false`).
  """
  @spec use_provider(provider(), keyword()) :: :ok
  def use_provider(provider, opts \\ []) when provider in [:none, :recaptcha, :altcha] do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    old_recaptcha = Application.get_env(:tymeslot, :recaptcha, [])

    on_exit(fn ->
      Application.put_env(:tymeslot, :captcha, old_captcha)
      Application.put_env(:tymeslot, :recaptcha, old_recaptcha)
    end)

    Application.put_env(
      :tymeslot,
      :captcha,
      provider: Atom.to_string(provider),
      booking_enabled: Keyword.get(opts, :booking_enabled, true),
      signup_enabled: Keyword.get(opts, :signup_enabled, false)
    )

    if provider == :recaptcha do
      Application.put_env(
        :tymeslot,
        :recaptcha,
        Keyword.merge(old_recaptcha,
          booking_min_score: 0.3,
          booking_action: "booking_form",
          expected_hostnames: []
        )
      )

      RecaptchaKeys.put_recaptcha_keys()
    end

    :ok
  end

  @doc "The extra booking params a visitor's browser submits under `provider`."
  @spec booking_captcha_params(provider()) :: map()
  def booking_captcha_params(:none), do: %{}
  def booking_captcha_params(:altcha), do: %{"altcha" => AltchaHelpers.solved_payload()}
  def booking_captcha_params(:recaptcha), do: %{"g-recaptcha-response" => "test-token"}

  @doc """
  Expects one siteverify call, answered as Google answers a human: success,
  score 0.9, the booking action and the hostname the tests use.
  """
  @spec expect_recaptcha_pass(keyword()) :: :ok
  def expect_recaptcha_pass(opts \\ []) do
    body = %{
      "success" => true,
      "score" => Keyword.get(opts, :score, 0.9),
      "action" => RecaptchaHelpers.booking_action(),
      "hostname" => List.first(RecaptchaHelpers.expected_hostnames()) || @fallback_hostname
    }

    expect_siteverify(body)
  end

  @doc "Expects one siteverify call, answered as Google answers a token it rejects."
  @spec expect_recaptcha_reject() :: :ok
  def expect_recaptcha_reject do
    expect_siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
  end

  defp expect_siteverify(body) do
    expect(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
    end)

    :ok
  end
end
