defmodule TymeslotWeb.E2E.ReorderTest do
  @moduledoc """
  Drag-to-reorder in the dashboard, through the hooks that implement it:
  `MeetingTypeSortable` on the meeting types list and `QuestionsSortable` on a
  meeting type's custom questions.

  The drag is Playwright's native one: the mouse presses on the item, moves
  over the target and releases, and the browser itself fires `dragstart`,
  `dragover` and `drop`. An item that lost `draggable`, or a handle that
  stopped receiving the pointer, never starts a drag, and the order on screen
  and in the database stays as it was.
  """
  use TymeslotWeb.BrowserCase, async: false

  @moduletag :e2e
  @moduletag :meeting_types
  @moduletag :custom_fields
  @moduletag sync: :browser

  import Tymeslot.TestHelpers.Eventually

  alias Ecto.UUID
  alias Tymeslot.MeetingTypes

  @types_list "#meeting-types-sortable-list"
  @type_items "#{@types_list} > [data-meeting-type-id]"
  # One meeting type form is open at a time; its list's id carries the form id.
  @questions_list "ul[id^='custom-questions-list-']"
  @question_items "#{@questions_list} > li[data-id]"

  test "dragging a meeting type to the top reorders the list and keeps the order", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)

    for {name, order} <- [{"Alpha Call", 100}, {"Bravo Call", 101}, {"Charlie Call", 102}] do
      insert(:meeting_type, user: user, name: name, sort_order: order)
    end

    before = db_type_names(user.id)
    assert Enum.take(before, -3) == ["Alpha Call", "Bravo Call", "Charlie Call"]
    last = length(before) - 1
    expected = ["Charlie Call" | List.delete(before, "Charlie Call")]

    conn =
      conn
      |> visit("/dashboard/meeting-settings")
      |> wait_for_live()
      |> assert_has("#{@types_list} [data-meeting-type-id]", count: length(before))

    assert screen_type_names(conn) == before

    drag_to_top(conn, @type_items, last, fn -> screen_type_names(conn) == expected end)

    conn
    |> assert_has("#app-flash-group-info", text: "Meeting types reordered")
    |> assert_has("#{@types_list}:not(.pointer-events-none)")

    eventually(fn -> db_type_names(user.id) == expected end, timeout: 5_000)
    assert screen_type_names(conn) == expected

    conn
    |> visit("/dashboard/meeting-settings")
    |> wait_for_live()
    |> assert_has("#{@types_list} [data-meeting-type-id]", count: length(before))

    assert screen_type_names(conn) == expected
  end

  test "dragging a booking question to the top saves the new order", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    meeting_type = insert(:meeting_type, user: user, name: "Questions Call")

    questions =
      for {label, i} <- Enum.with_index(["Company", "Role", "Agenda"]) do
        %{"id" => UUID.generate(), "type" => "short_text", "label" => label, "position" => i}
      end

    {:ok, _meeting_type} =
      MeetingTypes.update_meeting_type(meeting_type, %{"custom_fields" => questions})

    labels = Map.new(questions, &{&1["id"], &1["label"]})
    expected = ["Agenda", "Company", "Role"]

    conn = open_questions(conn, meeting_type)
    assert screen_question_labels(conn, labels) == ["Company", "Role", "Agenda"]

    drag_to_top(conn, @question_items, 2, fn ->
      screen_question_labels(conn, labels) == expected
    end)

    conn = assert_has(conn, "[aria-live='polite']", text: "All changes saved")

    eventually(fn -> db_question_labels(meeting_type, user) == expected end, timeout: 5_000)
    assert screen_question_labels(conn, labels) == expected

    conn = open_questions(conn, meeting_type)
    assert screen_question_labels(conn, labels) == expected
  end

  # Drags the item at `from` among `items` onto the upper edge of the first
  # one, so the hook inserts it at the top, until `moved?` holds. The hooks
  # load lazily, so a drag that lands before one is listening moves nothing;
  # it is then repeated, never stood in for.
  defp drag_to_top(conn, items, from, moved?) do
    eventually(
      fn ->
        drag(conn, "css=#{items} >> nth=#{from}",
          to: "css=#{items} >> nth=0",
          playwright: [target_position: %{x: 12, y: 2}]
        )

        moved?.()
      end,
      timeout: 5_000,
      interval: 200,
      message: "dragging the item at #{from} in #{items} never moved it to the top"
    )
  end

  defp open_questions(conn, meeting_type) do
    conn
    |> visit("/dashboard/meeting-settings")
    |> wait_for_live()
    |> click("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> click("[role='tab']", "Questions")
    |> assert_has("#{@questions_list} > li[data-id]", count: 3)
  end

  defp screen_type_names(conn), do: texts(conn, "#{@types_list} > [data-meeting-type-id] h2")

  # The labels in the order the rows stand on screen. Rows are matched to
  # questions by their `data-id`, and each row must show its own label.
  defp screen_question_labels(conn, labels) do
    conn
    |> evaluate_script("""
    return Array.from(document.querySelectorAll("#{@questions_list} > li[data-id]"))
      .map(li => [li.dataset.id, li.textContent]);
    """)
    |> Enum.map(fn [id, text] ->
      label = Map.fetch!(labels, id)
      assert text =~ label
      label
    end)
  end

  defp db_type_names(user_id) do
    user_id
    |> MeetingTypes.get_active_meeting_types()
    |> Enum.map(& &1.name)
  end

  defp db_question_labels(meeting_type, user) do
    meeting_type.id
    |> MeetingTypes.get_meeting_type(user.id)
    |> Map.fetch!(:custom_fields)
    |> Enum.sort_by(& &1.position)
    |> Enum.map(& &1.label)
  end
end
