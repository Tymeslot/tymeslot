defmodule Tymeslot.Test.CaptchaTestHelpers do
  @moduledoc """
  Puts a test's booking page under one bot-protection provider and builds
  what a visitor's browser would send for it.

  `use_provider/2` is scoped to the calling test, so a module using it may be
  `async: true`. The reCAPTCHA expectations go through Mox, in the mode
  `Mox.set_mox_from_context/1` picks for the module.
  """

  import ExUnit.Assertions, only: [assert: 1]
  import Mox, only: [expect: 3]
  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3, with_scoped_config: 3]

  alias Tymeslot.AppEnv
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Infrastructure.Security.RecaptchaHelpers
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.Test.RecaptchaKeys

  @type provider :: :none | :recaptcha | :altcha

  # The host the LiveView tests run on (`config/test.exs`).
  @hostname "localhost"
  @token "test-token"

  @doc """
  Sets the captcha provider and its toggles for the current test, and for
  `:recaptcha` the two key variables.

  Options: `:booking_enabled` (default `true`), `:signup_enabled` (default
  `false`).
  """
  @spec use_provider(provider(), keyword()) :: :ok
  def use_provider(provider, opts \\ []) when provider in [:none, :recaptcha, :altcha] do
    with_scoped_config(:tymeslot, :captcha, captcha_settings(provider, opts))

    if provider == :recaptcha do
      with_scoped_config(
        :tymeslot,
        :recaptcha,
        Keyword.merge(AppEnv.get_env(:tymeslot, :recaptcha, []),
          booking_min_score: 0.3,
          booking_action: "booking_form",
          expected_hostnames: [@hostname]
        )
      )

      RecaptchaKeys.put_recaptcha_keys()
    end

    :ok
  end

  @doc """
  As `use_provider/2`, for the whole node: a browser test's pages are served
  by processes a scoped override does not reach. Requires `async: false`.
  """
  @spec use_provider_node_wide(:none | :altcha, keyword()) :: :ok
  def use_provider_node_wide(provider, opts \\ []) when provider in [:none, :altcha] do
    setup_config(:tymeslot, :captcha, captcha_settings(provider, opts))
  end

  defp captcha_settings(provider, opts) do
    [
      provider: Atom.to_string(provider),
      booking_enabled: Keyword.get(opts, :booking_enabled, true),
      signup_enabled: Keyword.get(opts, :signup_enabled, false)
    ]
  end

  @doc "The extra booking params a visitor's browser submits under `provider`."
  @spec booking_captcha_params(provider()) :: map()
  def booking_captcha_params(:none), do: %{}
  def booking_captcha_params(:altcha), do: %{"altcha" => AltchaHelpers.solved_payload()}
  def booking_captcha_params(:recaptcha), do: %{"g-recaptcha-response" => @token}

  @doc """
  Expects one siteverify call carrying the token `booking_captcha_params/1`
  submits, answered as Google answers a human: success, score 0.9, the
  booking action and the hostname the tests use (`:score` and `:hostname`
  override).
  """
  @spec expect_recaptcha_pass(keyword()) :: :ok
  def expect_recaptcha_pass(opts \\ []) do
    body = %{
      "success" => true,
      "score" => Keyword.get(opts, :score, 0.9),
      "action" => RecaptchaHelpers.booking_action(),
      "hostname" =>
        Keyword.get(opts, :hostname, List.first(RecaptchaHelpers.expected_hostnames()))
    }

    expect_siteverify(body)
  end

  @doc "Expects one siteverify call, answered as Google answers a token it rejects."
  @spec expect_recaptcha_reject() :: :ok
  def expect_recaptcha_reject do
    expect_siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
  end

  defp expect_siteverify(body) do
    expect(HTTPClientMock, :post, fn _url, request_body, _headers, _opts ->
      assert URI.decode_query(request_body)["response"] == @token
      {:ok, %Req.Response{status: 200, body: Jason.encode!(body)}}
    end)

    :ok
  end
end
