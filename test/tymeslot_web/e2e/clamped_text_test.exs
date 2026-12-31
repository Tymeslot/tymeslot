defmodule TymeslotWeb.E2E.ClampedTextTest do
  @moduledoc """
  A meeting type's description on the booking page's schedule step is cut to
  a few lines, and Show more appears only when the cut actually hides text
  (`ClampedText`, in `assets/js/hooks/clamped_text.js`): whether it does
  depends on the width the page is drawn at, which only the browser knows.
  Show more opens the whole text and Show less folds it again.
  """

  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :bookings
  @moduletag sync: :browser

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles

  @block "[data-testid='meeting-type-description']"
  @toggle "#{@block} button[aria-controls]"

  @long_description String.duplicate(
                      "We talk through what you need, what has worked so far and what has not. ",
                      6
                    )

  # About 180 characters: within three lines of a desktop card (some 600px
  # wide), about five on a 320px phone.
  @medium_description "A short first call to get to know each other, " <>
                        "agree what you need and plan the next steps together, " <>
                        "with time at the end for any questions you bring along."

  test "Show more appears only for a description the cut hides, and opens and folds it",
       %{conn: conn} do
    %{username: username, user_id: user_id} = host()

    short = meeting_type(user_id, "Hello", "A quick hello.")
    long = meeting_type(user_id, "Deep dive", @long_description)

    # A description that fits shows whole, with no toggle.
    conn
    |> visit("/#{username}/#{Slugs.effective_slug(short)}")
    |> wait_for_live()
    |> assert_has(@block, text: "A quick hello.")
    |> assert_has("#{@block}:not([data-overflowing])")
    |> assert_attached(@toggle)
    |> refute_has(@toggle)

    # A long one is cut, and offers the rest.
    conn =
      conn
      |> visit("/#{username}/#{Slugs.effective_slug(long)}")
      |> wait_for_live()
      |> assert_has("#{@block}[data-overflowing]")
      |> assert_has("#{@toggle}[aria-expanded='false']", text: "Show more")

    assert cut?(conn)

    conn =
      conn
      |> click(@toggle)
      |> assert_has("#{@toggle}[aria-expanded='true']", text: "Show less")

    refute cut?(conn)

    conn =
      conn
      |> click(@toggle)
      |> assert_has("#{@toggle}[aria-expanded='false']", text: "Show more")

    assert cut?(conn)
  end

  test "narrowing the page to a phone offers Show more for text that fit before",
       %{conn: conn} do
    %{username: username, user_id: user_id} = host()
    medium = meeting_type(user_id, "Intro", @medium_description)

    conn =
      conn
      |> resize_window(1280, 900)
      |> visit("/#{username}/#{Slugs.effective_slug(medium)}")
      |> wait_for_live()
      |> assert_has("#{@block}:not([data-overflowing])")
      |> assert_attached(@toggle)
      |> refute_has(@toggle)

    refute cut?(conn)

    conn =
      conn
      |> resize_to_mobile()
      |> assert_has("#{@block}[data-overflowing]")
      |> assert_has(@toggle, text: "Show more")

    assert cut?(conn)
  end

  defp host do
    user = create_onboarded_user()
    insert(:calendar_integration, user: user)
    %{username: Profiles.get_profile(user.id).username, user_id: user.id}
  end

  defp meeting_type(user_id, name, description) do
    {:ok, meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user_id,
        name: name,
        description: description,
        duration_minutes: 30,
        is_active: true
      })

    meeting_type
  end

  # Whether the description's text runs past the box it is drawn in.
  defp cut?(conn) do
    evaluate_script(conn, """
    const text = document.querySelector("#{@block} [data-clamped-text]");
    return text.scrollHeight > text.clientHeight + 1;
    """)
  end
end
