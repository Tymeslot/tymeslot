defmodule TymeslotWeb.Themes.Shared.CustomQuestions.Events do
  @moduledoc """
  Theme-independent behaviour for the custom-questions LiveComponents.

  Each themed renderer (Quill, Rhythm, ...) delegates its `handle_event/3`
  callbacks here and pipes its render assigns through `assign_render_state/1`
  so the bubbling semantics and derived render assigns stay identical
  across themes.

  `answer` and `multi_toggle` answer the question the event names
  (`question`, which every shared input sends; an id the engine does not
  have answers nothing), else the one on show. A question answered by a
  click sends its choice as `choice`, one typed into its text as `value`.
  `answer` replaces the answer; `multi_toggle`, which every checkbox sends,
  adds the choice to it or takes it off again.
  `all_questions/1` serves a screen that asks every question at once.

  The events are `answer`, `multi_toggle`, `next_step` and `back_step` (the
  canonical navigation names every step uses, `Shared.StepEvents`), plus a
  theme's own `theme:<name>` events, relayed untouched; anything else is
  dropped with a warning. Events are relayed under the moment the component
  renders (`StepEvents.moment/1`), `:questions` when it has none.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.CustomFields
  alias TymeslotWeb.Themes.Shared.CustomQuestions.AnswerNormaliser
  alias TymeslotWeb.Themes.Shared.CustomQuestions.Engine
  alias TymeslotWeb.Themes.Shared.StepEvents

  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("answer", params, socket) do
    case asked(socket.assigns.engine, params) do
      nil ->
        {:noreply, socket}

      definition ->
        value =
          AnswerNormaliser.normalise(params["choice"] || params["value"], definition["type"])

        send(self(), {:step_event, moment(socket), :answer, {definition["id"], value}})
        {:noreply, socket}
    end
  end

  def handle_event("multi_toggle", %{"choice" => key} = params, socket) do
    %Engine{} = engine = socket.assigns.engine

    case asked(engine, params) do
      nil ->
        {:noreply, socket}

      %{"id" => id} = definition ->
        next = toggle(definition, Map.get(engine.answers, id), key)
        send(self(), {:step_event, moment(socket), :answer, {id, next}})
        {:noreply, socket}
    end
  end

  def handle_event("next_step", _params, socket) do
    send(self(), {:step_event, moment(socket), :next_step, nil})
    {:noreply, socket}
  end

  def handle_event("back_step", _params, socket) do
    send(self(), {:step_event, moment(socket), :back_step, nil})
    {:noreply, socket}
  end

  # A theme's own event, relayed untouched like `Shared.StepEvents` does.
  def handle_event("theme:" <> _name = event, params, socket) do
    send(self(), {:step_event, moment(socket), event, params})
    {:noreply, socket}
  end

  # Anything else is dropped, never raised on: a stray event must not crash
  # a public page. It leaves a warning, since it means a template sends a
  # name this step does not know.
  def handle_event(event, _params, socket) do
    StepEvents.log_ignored(socket.assigns, moment(socket), event)
    {:noreply, socket}
  end

  # A note is one checkbox, whose answer is the acknowledgement or none; a
  # multiple choice is the list of the options ticked.
  defp toggle(%{"type" => "note"}, %{"confirmed" => true}, _key), do: nil
  defp toggle(%{"type" => "note"}, _unconfirmed, key), do: AnswerNormaliser.normalise(key, "note")

  defp toggle(_definition, current, key) do
    current = current || []
    if key in current, do: List.delete(current, key), else: [key | current]
  end

  # The questions component's moment; `:questions`, the classic journey's,
  # when it was rendered without one.
  defp moment(socket) do
    StepEvents.moment(socket.assigns) || :questions
  end

  # The question an answer is for: the one the event names (every input
  # sends its question's id as `question`, so a screen showing every
  # question at once answers the right one), or none when the engine has
  # no such question, so a crafted id answers nothing; the one on show for
  # an event that names none.
  defp asked(%Engine{definitions: definitions}, %{"question" => id}),
    do: Enum.find(definitions, &(&1["id"] == id))

  defp asked(%Engine{} = engine, _params), do: Engine.current_definition(engine)

  @spec assign_render_state(Phoenix.LiveView.Socket.assigns()) ::
          Phoenix.LiveView.Socket.assigns()
  def assign_render_state(assigns) do
    engine = assigns.engine
    definition = Engine.current_definition(engine)
    total = Engine.total(engine)

    assigns
    |> assign(:definition, definition)
    |> assign(:value, Map.get(engine.answers, definition["id"]))
    |> assign(:error, Map.get(engine.errors, definition["id"]))
    |> assign(:index, engine.current_index)
    |> assign(:total, total)
    |> assign(:last?, engine.current_index == total - 1)
  end

  @doc """
  Every question at once, for a screen that shows them all above the
  details form and sends them with it (Fixture Two's second screen): each
  definition with its answer and the error to show under it. The error
  shows for a question the submit refused (`:refused_questions`, set by
  `BookingSubmissionHandlerComponent` on every submit, kept apart from
  `:validation_errors`, which the form's own validation replaces on each
  keystroke) or one the booker has answered
  (`Engine`'s `touched`), for as long as its answer still fails; it is the
  answer's own message, so it clears as the answer is put right. A screen
  with no questions, or no engine, gets an empty list.
  """
  @spec all_questions(map()) :: [%{definition: map(), value: any(), error: String.t() | nil}]
  def all_questions(%{engine: %Engine{} = engine} = assigns) do
    refused = assigns[:refused_questions] || MapSet.new()

    Enum.map(engine.definitions, fn definition ->
      id = definition["id"]
      value = Map.get(engine.answers, id)
      shown? = MapSet.member?(engine.touched, id) or MapSet.member?(refused, id)

      error =
        case CustomFields.validate_answer(value, definition) do
          {:error, message} when shown? -> message
          _valid_or_unseen -> nil
        end

      %{definition: definition, value: value, error: error}
    end)
  end

  def all_questions(_assigns), do: []
end
