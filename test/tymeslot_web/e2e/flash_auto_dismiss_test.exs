defmodule TymeslotWeb.E2E.FlashAutoDismissTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Announcements
  alias Tymeslot.AnnouncementsSingleTestCatalog
  alias Tymeslot.Repo

  @moduletag :e2e
  @moduletag :notifications

  # A flash dismisses itself after six seconds. That dismissal must not reach
  # an open `<.modal>` as a click outside it: were it to, signing in with an
  # unseen announcement would lose the "What's new" modal, and mark the
  # announcement seen, without the user touching anything.
  #
  # Only a browser runs the Flash hook, LiveView's click-away and the modal
  # together, which is why this lives here rather than in a LiveView test.

  setup do
    previous_catalogs = Application.get_env(:tymeslot, :announcement_catalogs)
    Application.put_env(:tymeslot, :announcement_catalogs, [AnnouncementsSingleTestCatalog])

    on_exit(fn ->
      Application.put_env(:tymeslot, :announcement_catalogs, previous_catalogs)
    end)

    :ok
  end

  test "the sign-in flash dismisses itself and leaves the announcement modal open",
       %{conn: conn} do
    {conn, user} =
      log_in_via_browser(conn, %{
        # Before the test announcement was published, so it is unseen.
        inserted_at: ~N[2025-12-01 00:00:00],
        dashboard_tour_seen_at: DateTime.utc_now(:second)
      })

    conn
    |> assert_has("#app-flash-group-info")
    |> assert_has("#announcement-modal-modal", text: "Single test announcement")
    # Gone once the dismissal has reached the server and come back. The flash
    # outlives the default wait, so the assertion is allowed to wait it out.
    |> refute_has("#app-flash-group-info", timeout: 10_000)
    |> refute_attached("#app-flash-group-info")
    |> assert_has("#announcement-modal-modal", text: "Single test announcement")

    assert [%{key: "test_solo"}] = Announcements.list_for(Repo.reload!(user))

    # The modal is still the user's to close, and closing it is what marks the
    # announcement seen.
    conn
    |> click_button("Got it")
    |> refute_attached("#announcement-modal-modal")

    assert Announcements.list_for(Repo.reload!(user)) == []
  end
end
