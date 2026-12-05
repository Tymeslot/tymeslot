defmodule TymeslotWeb.AuthLiveSignupTimingTest do
  @moduledoc """
  The time-to-submit check on the sign-up form: a sign-up sent the instant the
  form appears is refused with a message the visitor can act on and creates
  no account; sent again a second later, it goes through. The form is timed
  whether the page opens on it or moves to it from the login screen.
  """
  # Sets the global threshold.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :auth
  @moduletag :security
  @moduletag sync: :app_env

  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Auth
  alias Tymeslot.Clock
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SubmitTiming

  setup do
    RateLimiter.clear_all()
    freeze_clock(~U[2026-06-10 12:00:00Z])

    original_enforce = Application.get_env(:tymeslot, :enforce_legal_agreements)
    Application.put_env(:tymeslot, :enforce_legal_agreements, true)

    previous = Application.get_env(:tymeslot, SubmitTiming)
    Application.put_env(:tymeslot, SubmitTiming, min_ms: 1_000)

    on_exit(fn ->
      Application.put_env(:tymeslot, :enforce_legal_agreements, original_enforce)
      Application.put_env(:tymeslot, SubmitTiming, previous)
    end)

    :ok
  end

  defp sign_up(view, email) do
    view
    |> form("#signup-form", %{
      "user" => %{
        "email" => email,
        "password" => "ValidPassword123!",
        "terms_accepted" => "true",
        "website" => ""
      }
    })
    |> render_submit()
  end

  defp wait_a_second, do: freeze_clock(DateTime.add(Clock.utc_now(), 1, :second))

  test "refuses a sign-up sent as the form appears, then accepts it a second later",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/signup")

    html = sign_up(view, "quick@example.com")

    assert html =~ SubmitTiming.message()
    refute Auth.get_user_by_email("quick@example.com")

    wait_a_second()
    sign_up(view, "quick@example.com")

    assert render(view) =~ "Account created successfully"
    assert Auth.get_user_by_email("quick@example.com")
  end

  test "times the form when the visitor moves to it from the login screen", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/auth/login")
    view |> element("button", "Sign up") |> render_click()

    html = sign_up(view, "moved@example.com")

    assert html =~ SubmitTiming.message()
    refute Auth.get_user_by_email("moved@example.com")
  end
end
