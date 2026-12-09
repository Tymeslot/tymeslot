defmodule TymeslotWeb.E2E.ClipboardCopyTest do
  @moduledoc """
  The dashboard's copy buttons put the exact text on the clipboard and say
  so. Each is copied in the browser, inside the click, by `CopyOnClick`
  (`assets/js/utility_hooks.js`), confirmed by its toast and recorded as the
  profile's first share:

    * the sidebar's booking link;
    * an embed snippet, carried by its button exactly as the card shows it.

  The browser context is granted `clipboard-read` and `clipboard-write`, so
  the page's own `navigator.clipboard.writeText` runs for real and the test
  reads the clipboard back with `navigator.clipboard.readText()`. Were a hook
  to stop writing, the clipboard would still hold what it held before. Each
  page also counts its writes, passing every one on, so a copy written twice
  fails as surely as one never written.

  A page served over plain HTTP has no `navigator.clipboard`. The test server
  is on localhost, which browsers treat as secure, so that case takes the
  property away from the page and keeps it aside for reading the result.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :dashboard
  @moduletag browser_context_opts: [permissions: ["clipboard-read", "clipboard-write"]]
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually

  alias PhoenixTest.Playwright.Config
  alias PlaywrightEx.BrowserContext
  alias Tymeslot.Profiles
  alias TymeslotWeb.Endpoint

  @write_counter """
  window.__clipboardWrites = 0;
  if (navigator.clipboard) {
    const writeText = navigator.clipboard.writeText.bind(navigator.clipboard);
    navigator.clipboard.writeText = (text) => {
      window.__clipboardWrites += 1;
      return writeText(text);
    };
  }
  """

  @insecure_context """
  window.__clipboard = navigator.clipboard;
  Object.defineProperty(navigator, "clipboard", { value: undefined });
  """

  setup %{conn: conn} do
    add_init_script(conn, @write_counter)
  end

  test "the sidebar copies the booking link and records the first share",
       %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    %{username: username} = Profiles.get_profile(user.id)
    refute_shared(user)

    conn =
      conn
      |> visit("/dashboard/settings")
      |> wait_for_live()
      |> click("#copy-scheduling-link")
      |> assert_has("p", text: "Scheduling link copied to clipboard!")

    link = "#{Endpoint.url()}/#{username}"
    assert copied(conn, &(&1 == link)) == link
    assert writes(conn) == 1

    # The copy also tells the server, which stamps the first share.
    eventually_shared(user)
  end

  test "over plain HTTP the link is copied too, and the focus stays on the button",
       %{conn: conn} do
    add_init_script(conn, @insecure_context)
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    %{username: username} = Profiles.get_profile(user.id)

    conn =
      conn
      |> visit("/dashboard/settings")
      |> wait_for_live()
      |> click("#copy-scheduling-link")
      |> assert_has("p", text: "Scheduling link copied to clipboard!")
      |> assert_has("#copy-scheduling-link:focus")

    link = "#{Endpoint.url()}/#{username}"
    assert evaluate_script(conn, "return window.__clipboard.readText()") == link
    assert writes(conn) == 0
    eventually_shared(user)
  end

  test "an embed snippet copies exactly the code shown beside it", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    %{username: username} = Profiles.get_profile(user.id)
    refute_shared(user)

    copy = "#embed-copy-inline"

    conn =
      conn
      |> visit("/dashboard/embed")
      |> wait_for_live()
      |> click(copy)
      |> assert_has("p", text: "Code copied to clipboard!")

    snippet = copied(conn, &String.contains?(&1, "data-username"))
    assert writes(conn) == 1

    assert snippet =~ ~s(<div id="tymeslot-booking" data-username="#{username}")
    assert snippet =~ ~s(<script src="#{Endpoint.url()}/embed.js" async></script>)

    # What the organiser read on the card is what they pasted, line by line;
    # the card only drops the indentation.
    shown =
      evaluate_script(
        conn,
        "return document.querySelector(arguments[0]).parentElement.querySelector('code').innerText",
        [copy]
      )

    assert lines(snippet) == lines(shown)
    eventually_shared(user)
  end

  test "over plain HTTP an embed snippet is copied too", %{conn: conn} do
    add_init_script(conn, @insecure_context)
    {conn, user} = log_in_via_browser(conn)
    insert(:calendar_integration, user: user, is_active: true)
    %{username: username} = Profiles.get_profile(user.id)

    conn =
      conn
      |> visit("/dashboard/embed")
      |> wait_for_live()
      |> click("#embed-copy-inline")
      |> assert_has("p", text: "Code copied to clipboard!")
      |> assert_has("#embed-copy-inline:focus")

    snippet = evaluate_script(conn, "return window.__clipboard.readText()")
    assert snippet =~ ~s(<div id="tymeslot-booking" data-username="#{username}")
    assert writes(conn) == 0
    eventually_shared(user)
  end

  defp add_init_script(conn, source) do
    {:ok, _result} =
      BrowserContext.add_init_script(conn.context_id,
        source: source,
        timeout: Config.global(:timeout)
      )

    :ok
  end

  # What the clipboard holds once `ready?` accepts it, read back through the
  # browser's own API. The write may land a moment after the toast, so the
  # read polls rather than trusting the first answer.
  defp copied(conn, ready?) do
    eventually(
      fn ->
        text = evaluate_script(conn, "return navigator.clipboard.readText()")
        ready?.(text) && text
      end,
      timeout: 3_000,
      message: "the clipboard never held the copied text"
    )
  end

  defp writes(conn), do: evaluate_script(conn, "return window.__clipboardWrites;")

  defp lines(text), do: text |> String.split("\n") |> Enum.map(&String.trim/1)

  # Nothing before the copy (signing in, the page's mount) stamps the first
  # share, so the stamp afterwards is the copy's.
  defp refute_shared(user),
    do: assert(Profiles.get_profile(user.id).booking_link_first_shared_at == nil)

  defp eventually_shared(user) do
    eventually(
      fn -> match?(%DateTime{}, Profiles.get_profile(user.id).booking_link_first_shared_at) end,
      timeout: 3_000,
      message: "the copy was never recorded as the booking link's first share"
    )
  end
end
