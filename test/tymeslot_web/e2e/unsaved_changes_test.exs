defmodule TymeslotWeb.E2E.UnsavedChangesTest do
  @moduledoc """
  The `UnsavedChanges` hook (`assets/js/hooks/unsaved_changes.js`) on its two
  kinds of form:

    * An autosaving form (the display name in profile settings) asks before
      the tab is closed or reloaded while typed text is not yet saved, and
      stops asking once the server confirms the save. A value the server
      refuses keeps the guard up.
    * An explicit-submit editor (an open poll's editor) holds a link to
      another dashboard section, or the browser's Back button, while changes
      are unsaved, and lets it go only when the host says so.

  The LiveView tests stand in for the hook by sending its events by hand;
  these prove the hook itself holds, sends and follows them.

  The tab-close prompt is the browser's own `beforeunload` dialog. The guard
  is read where the browser decides: the page is reloaded, and the guard is
  up when the browser raises the dialog (declined here, so the page stays) and
  down when the page reloads without one. Text is typed key by key, as the
  browser raises the dialog only for a page the visitor has interacted with.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :profiles
  @moduletag :polls
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually

  alias PhoenixTest.Playwright.Config
  alias PlaywrightEx.Frame
  alias Tymeslot.Polls
  alias Tymeslot.Profiles

  @display_name "#display-name-form input[name='full_name']"
  @display_name_status "#display-name-form-status"

  @editor "[data-testid='poll-editor']"
  @leave_modal "#leave-poll-editor-modal"
  @locations_link "a[data-phx-link][href='/dashboard/locations']"
  @polls_link "a[data-phx-link][href='/dashboard/polls']"

  @tag accept_dialogs: false
  test "the display name asks before the tab closes until its text is saved", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)

    conn =
      conn
      |> visit("/dashboard/settings")
      |> wait_for_live()
      |> assert_has(@display_name)

    # Clicked into, so the browser would raise the dialog if the guard were
    # up, but nothing typed.
    conn = click(conn, @display_name)
    refute leaving_held?(conn), "a form with nothing typed held the tab"

    # Typed over the selected name, as a person would, and still in the
    # field: nothing has reached the server. (Filling the field clears it
    # first, and the change event that sends saves an empty name.)
    conn = wait_for_live(conn)
    conn = type_over(conn, @display_name, "Ada Lovelace")
    assert leaving_held?(conn), "typed text not yet saved did not hold the tab"

    # Leaving the field saves it, and the server's confirmation lets go.
    conn =
      conn
      |> press_key("Tab")
      |> assert_has("#{@display_name_status}[data-autosave-status='saved']")

    assert Profiles.get_profile(user.id).full_name == "Ada Lovelace"
    refute leaving_held?(conn), "a saved display name still held the tab"

    # A value the server refuses stays unsaved, and so stays guarded.
    conn =
      conn
      |> wait_for_live()
      |> type_over(@display_name, "12345")
      |> press_key("Tab")
      |> assert_has("#display-name-form", text: "Name cannot be only numbers")

    assert leaving_held?(conn), "a refused display name let the tab close"
    assert Profiles.get_profile(user.id).full_name == "Ada Lovelace"
  end

  test "an open poll's editor holds a link elsewhere until the host chooses to leave", %{
    conn: conn
  } do
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    poll = insert_open_poll(user)

    conn =
      conn
      |> visit("/dashboard/polls")
      |> wait_for_live()
      |> click("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
      |> click("[data-testid='poll-edit-details']")
      |> assert_has(@editor)
      |> fill_field("#{@editor} input[name='poll[title]']", "Team offsite")

    # The link is held and the host asked; keeping on editing keeps the text
    # and the page.
    conn =
      conn
      |> click(@locations_link)
      |> assert_has(@leave_modal, text: "Leave without saving?")
      |> click("#leave-poll-editor-cancel")
      |> refute_has(@leave_modal)
      |> refute_attached(@leave_modal)
      |> assert_has("#{@editor} input[name='poll[title]']")

    assert_path(conn, "/dashboard/polls")
    assert field_value(conn, "#{@editor} input[name='poll[title]']") == "Team offsite"

    # Asked again, leaving follows the link that was held, and saves nothing.
    conn
    |> click(@locations_link)
    |> assert_has(@leave_modal)
    |> click("[data-testid='confirm-leave-poll-editor']")
    |> assert_has("[data-testid='locations-page']")

    assert_path(conn, "/dashboard/locations")
    assert {:ok, %{title: "Offsite"}} = Polls.get_poll_for_host(poll.id, user.id)
  end

  test "an open poll's editor holds the browser's Back button until the host chooses to leave", %{
    conn: conn
  } do
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    poll = insert_open_poll(user)

    # Reached from another section, so Back has somewhere to go.
    conn =
      conn
      |> visit("/dashboard/locations")
      |> wait_for_live()
      |> click(@polls_link)
      |> click("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
      |> click("[data-testid='poll-edit-details']")
      |> assert_has(@editor)
      |> fill_field("#{@editor} input[name='poll[title]']", "Team offsite")

    # Back is held and the host asked; keeping on editing keeps the text, the
    # page and its address.
    conn =
      conn
      |> execute_script("history.back()")
      |> assert_has(@leave_modal, text: "Leave without saving?")
      |> click("#leave-poll-editor-cancel")
      |> refute_has(@leave_modal)
      |> refute_attached(@leave_modal)

    assert_path(conn, "/dashboard/polls")
    assert field_value(conn, "#{@editor} input[name='poll[title]']") == "Team offsite"

    # Asked again, leaving takes the step back, and saves nothing.
    conn
    |> execute_script("history.back()")
    |> assert_has(@leave_modal)
    |> click("[data-testid='confirm-leave-poll-editor']")
    |> assert_has("[data-testid='locations-page']")

    assert_path(conn, "/dashboard/locations")
    assert {:ok, %{title: "Offsite"}} = Polls.get_poll_for_host(poll.id, user.id)
  end

  defp insert_open_poll(user) do
    deadline = DateTime.add(DateTime.utc_now(:second), 3, :day)

    poll =
      insert(:poll,
        user: user,
        status: :open,
        title: "Offsite",
        timezone: "Etc/UTC",
        meeting_type_id: nil,
        deadline_at: deadline
      )

    insert(:poll_time_slot, poll: poll, start_time: DateTime.add(deadline, 4, :day))
    poll
  end

  # Replaces the field's text with `text`, typed key by key: select all, then
  # type over the selection.
  defp type_over(conn, selector, text) do
    conn
    |> press(selector, "Control+a")
    |> type(selector, text)
  end

  defp field_value(conn, selector) do
    evaluate_script(conn, "return document.querySelector(arguments[0]).value;", [selector])
  end

  # Whether closing the tab now would ask first: the page is reloaded and the
  # browser's `beforeunload` dialog, if one is raised, is declined, which
  # leaves the page where it is. A page that reloaded without asking has lost
  # the marker set on it.
  defp leaving_held?(conn) do
    test = self()
    flush_dialogs()
    execute_script(conn, "window.__stillHere = true;")

    with_dialog(
      conn,
      fn dialog ->
        send(test, {:beforeunload_dialog, dialog})
        :dismiss
      end,
      fn conn ->
        execute_script(conn, "setTimeout(() => location.reload(), 0);")

        eventually(fn -> dialog_pending?() or reloaded?(conn) end,
          timeout: 5_000,
          message: "the page neither asked before reloading nor reloaded"
        )

        conn
      end
    )

    flush_dialogs()
  end

  # Whether a dialog was raised since the last flush, taking those reports
  # out of the mailbox.
  defp flush_dialogs(raised? \\ false) do
    receive do
      {:beforeunload_dialog, _dialog} -> flush_dialogs(true)
    after
      0 -> raised?
    end
  end

  defp dialog_pending? do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.any?(messages, &match?({:beforeunload_dialog, _dialog}, &1))
  end

  defp reloaded?(conn) do
    match?(
      {:ok, true},
      Frame.evaluate(conn.frame_id,
        expression: "window.__stillHere === undefined",
        is_function: false,
        timeout: Config.global(:timeout)
      )
    )
  end
end
