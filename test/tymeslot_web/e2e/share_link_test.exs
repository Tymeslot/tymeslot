defmodule TymeslotWeb.E2E.ShareLinkTest do
  @moduledoc """
  "Send them your link" on the onboarding live step (`ShareLink`, in
  `assets/js/hooks/share_link.js`) hands the server-built message to the
  device: to the share sheet where there is one and no recipient was typed,
  and as a mail draft addressed to the first person once their address is.
  Either way the server is told, the card confirms how, and Go to dashboard
  unlocks.

  Headless Chromium has no share sheet and no mail client to inspect, so
  `navigator.share` and the anchor click that opens a `mailto:` are replaced
  on the page with recorders (`record_sharing/1`); the hook, the server round
  trip and the page's confirmation are the app's own.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :onboarding
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.OnboardingTestHelpers, only: [stub_free_calendar: 0]

  alias Tymeslot.Onboarding
  alias Tymeslot.Profiles
  alias TymeslotWeb.Endpoint

  @send "#onboarding-send-link"
  @kept "#onboarding-kept"

  setup do
    stub_free_calendar()
    :ok
  end

  test "with no address typed, the message goes to the share sheet", %{conn: conn} do
    user = host_on_the_live_step()
    message = message_for(user, "Ada")

    conn =
      conn
      |> open_live_step(user)
      |> fill_field("#onboarding-first-person-name", "Ada")
      |> assert_has("#{@send}[data-share-text='#{message}']")
      |> click(@send)
      |> assert_has(@kept, text: "Sent")
      |> assert_has("#onboarding-finish:not([aria-disabled])")

    assert recorded(conn) == %{"shared" => [%{"text" => message}], "opened" => []}
    eventually_shared(user)
  end

  test "with an address typed, the draft goes to it even where a sheet exists",
       %{conn: conn} do
    user = host_on_the_live_step()
    message = message_for(user, "Ada")

    conn =
      conn
      |> open_live_step(user)
      |> fill_field("#onboarding-first-person-name", "Ada")
      |> fill_field("#onboarding-first-person-email", "ada@example.com")
      |> assert_has("#{@send}[data-share-to='ada@example.com']")
      |> click(@send)
      |> assert_has(@kept, text: "Opened in your email app")
      |> assert_has("#onboarding-finish:not([aria-disabled])")

    assert %{"shared" => [], "opened" => [draft]} = recorded(conn)

    assert draft ==
             "mailto:ada@example.com?subject=Book%20a%20time%20with%20me&body=" <>
               URI.encode(message, &URI.char_unreserved?/1)

    eventually_shared(user)
  end

  # Signs in a host who has not shared their link yet and opens the live step
  # with the device's sharing recorded.
  defp open_live_step(conn, user) do
    assert Profiles.get_profile(user.id).booking_link_first_shared_at == nil

    conn
    |> submit_login(user)
    |> assert_has("#onboarding-stage")
    |> visit("/onboarding/ready")
    |> wait_for_live()
    |> assert_has(~s(#onboarding-finish[aria-disabled="true"]))
    |> record_sharing()
  end

  defp message_for(user, name) do
    url = "#{Endpoint.url()}/#{Profiles.get_profile(user.id).username}"
    "Hi #{name}, you can pick a time with me here: #{url}"
  end

  defp eventually_shared(user) do
    eventually(
      fn -> match?(%DateTime{}, Profiles.get_profile(user.id).booking_link_first_shared_at) end,
      timeout: 3_000,
      message: "the share was never recorded as the booking link's first share"
    )
  end

  # As the wizard leaves a host who has chosen a link, connected a calendar
  # and confirmed a meeting type: the live step is the next one.
  defp host_on_the_live_step do
    user = insert(:user, onboarding_completed_at: nil)
    insert(:profile, user: user, username: "sharehost#{System.unique_integer([:positive])}")
    insert(:calendar_integration, user: user)
    {:ok, _confirmed} = Onboarding.confirm_meeting_step(user)
    user
  end

  # A share sheet that takes what it is given, and a mail client that
  # notes the draft it would open instead of leaving the page.
  defp record_sharing(conn) do
    execute_script(conn, """
    window.__sharing = {shared: [], opened: []};
    navigator.share = (data) => { window.__sharing.shared.push(data); return Promise.resolve(); };
    navigator.canShare = () => true;
    HTMLAnchorElement.prototype.click = function () { window.__sharing.opened.push(this.href); };
    """)
  end

  defp recorded(conn), do: evaluate_script(conn, "return window.__sharing")
end
