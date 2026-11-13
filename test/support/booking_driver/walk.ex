defmodule TymeslotWeb.BookingDriver.Walk do
  @moduledoc """
  The whole booking behind `TymeslotWeb.BookingDriver.book/2`: asks the page
  what it wants next and takes the step for it, until the attendee form.
  """

  import ExUnit.Assertions, only: [flunk: 1]
  import Phoenix.LiveViewTest
  import TymeslotWeb.BookingDriver.Page

  alias Phoenix.LiveViewTest.View
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page

  @meeting_type Page.selector(:meeting_type)
  @length Page.selector(:length)
  @answer Page.selector(:answer)
  @attendee Page.selector(:attendee)
  @restart Page.selector(:restart)

  @max_moves 24
  @outcome_wait_ms 10_000

  @default_attendee %{name: "Test Booker", email: "booker@example.com", message: ""}

  @spec book(View.t(), keyword()) :: String.t() | {:error, term()}
  def book(view, opts), do: drive(view, opts, MapSet.new(), @max_moves)

  defp drive(_view, _opts, done, 0) do
    flunk(
      "BookingDriver.book/2 moved #{@max_moves} times without reaching the attendee form " <>
        "(done: #{inspect(MapSet.to_list(done))}); a required question with no answer " <>
        "in :answers keeps the page where it is"
    )
  end

  defp drive(view, opts, done, moves_left) do
    case view |> tap(&render_async/1) |> next_ask(done, opts[:meeting_type]) do
      :attendee ->
        finish(view, opts)

      ask ->
        do_ask(view, ask, opts)
        drive(view, opts, mark(done, ask), moves_left - 1)
    end
  end

  # A meeting type asked for by name is checked even where the page renders
  # no choice (a defaulted type): once the page asks for anything that needs
  # it, `choose_meeting_type/2` confirms that the booking holds that type.
  defp next_ask(view, done, wanted) do
    ask =
      cond do
        :meeting_type not in done and has_element?(view, @meeting_type) -> :meeting_type
        :length not in done and has_element?(view, @length) -> :length
        :slot not in done and slot_picker?(view) -> :slot
        true -> question_or_attendee(view, done)
      end

    if ask not in [:meeting_type, :continue] and :meeting_type not in done and wanted != nil,
      do: :meeting_type,
      else: ask
  end

  defp question_or_attendee(view, done) do
    case pending_question(view, done) do
      nil -> if has_element?(view, @attendee), do: :attendee, else: :continue
      question -> {:answer, question}
    end
  end

  defp do_ask(view, :meeting_type, opts),
    do: BookingDriver.choose_meeting_type(view, opts[:meeting_type] || first_meeting_type(view))

  defp do_ask(view, :length, opts),
    do: BookingDriver.choose_length(view, opts[:length] || first_length(view))

  defp do_ask(view, :slot, opts), do: book_slot(view, opts[:date], opts[:time])

  defp do_ask(view, {:answer, question}, opts) do
    case Map.fetch(Keyword.get(opts, :answers, %{}), question) do
      {:ok, value} -> BookingDriver.answer(view, question, value)
      :error -> :ok
    end
  end

  defp do_ask(view, :continue, _opts), do: BookingDriver.continue(view)

  defp mark(done, :continue), do: done
  defp mark(done, ask), do: MapSet.put(done, ask)

  defp book_slot(view, nil, _time), do: BookingDriver.pick_first_slot(view)
  defp book_slot(view, iso, nil), do: BookingDriver.pick_first_slot(view, on: iso)
  defp book_slot(view, iso, time), do: BookingDriver.pick_slot(view, iso, time)

  defp finish(view, opts) do
    attendee = Keyword.get(opts, :attendee, @default_attendee)
    captcha = Keyword.get(opts, :captcha, %{})

    case Keyword.get(opts, :until, :confirmation) do
      :attendee ->
        render(view)

      :submitted ->
        BookingDriver.submit(view, attendee, captcha: captcha)

      :confirmation ->
        _page = BookingDriver.submit(view, attendee, captcha: captcha)

        await_confirmation(view)
    end
  end

  @doc "The attendee `book/2` submits unless `:attendee` is given."
  @spec default_attendee() :: map()
  def default_attendee, do: @default_attendee

  @doc "Waits for the outcome offering a fresh start, then returns the page."
  @spec await_confirmation(View.t()) :: String.t()
  def await_confirmation(view) do
    wait(
      fn -> has_element?(view, @restart) end,
      "the booking never reached an outcome offering a fresh start",
      @outcome_wait_ms
    )

    render(view)
  end

  defp first_meeting_type(view) do
    case BookingDriver.meeting_types(view) do
      [duration | _rest] -> duration
      [] -> flunk("the page offers no meeting type")
    end
  end

  defp first_length(view) do
    case BookingDriver.lengths(view) do
      [minutes | _rest] -> minutes
      [] -> flunk("the page offers no length")
    end
  end

  # A page is a slot picker when it shows a day or a slot control, before or
  # after `load/1` runs its mounted pushes (a week grid shows its slots only
  # once it has asked for its week).
  defp slot_picker?(view) do
    BookingDriver.shows_picker?(view) or
      (mounted_pushes(view) != [] and BookingDriver.load(view) == :ok and
         BookingDriver.shows_picker?(view))
  end

  defp pending_question(view, done) do
    view
    |> attribute(@answer, "data-question")
    |> Enum.uniq()
    |> Enum.find(&({:answer, &1} not in done))
  end
end
