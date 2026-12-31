defmodule TymeslotWeb.Themes.Shared.CustomQuestions.Engine do
  @moduledoc """
  Pure state machine for the booker-facing custom questions wizard step.

  Holds the ordered snapshot of definitions, the booker's in-progress
  answers, per-question errors, and the current sub-page index. Has no
  knowledge of LiveView — themes wrap the state and render one
  definition at a time.

  The `touched` MapSet tracks which question ids the booker has already
  answered at least once. It's reserved for the theme integration to gate
  inline error rendering ("show errors only on touched fields"). The
  engine itself does not enforce this rule.
  """

  alias Tymeslot.CustomFields

  @type t :: %__MODULE__{
          definitions: [map()],
          current_index: non_neg_integer(),
          answers: %{String.t() => any()},
          errors: %{String.t() => String.t()},
          touched: term(),
          pending_review: boolean(),
          confirmed: boolean()
        }

  defstruct definitions: [],
            current_index: 0,
            answers: %{},
            errors: %{},
            touched: MapSet.new(),
            pending_review: false,
            confirmed: false

  @spec init([map()]) :: t()
  def init(definitions) when is_list(definitions) do
    %__MODULE__{definitions: Enum.sort_by(definitions, &position/1)}
  end

  @doc """
  Seeds answers the booker has not given in this session — the ones a
  reschedule carries over from the booking being moved.

  Deliberately not `answer/3`: these are answers to be *shown*, not answers
  the booker has just made, so they leave `touched` alone. The theme gates
  inline errors on that set, and marking a carried-over answer as touched
  would put an error under a question the booker has not looked at yet.

  Seeding anything raises `pending_review`. Carried answers validate, so
  without it the booking step would wave the booker straight past the only
  screen that shows them and submit them unseen. `mark_reviewed/1` lowers it
  once the wizard has been walked.

  Carried answers merge *under* whatever the state already holds, and ids the
  definitions do not carry are ignored.
  """
  @spec prefill(t(), %{String.t() => any()}) :: t()
  def prefill(%__MODULE__{} = s, answers) when is_map(answers) do
    carried = Map.take(answers, Enum.map(s.definitions, & &1["id"]))

    %{
      s
      | answers: Map.merge(carried, s.answers),
        pending_review: s.pending_review or map_size(carried) > 0
    }
  end

  @doc """
  Records that the booker has walked the questions step, so the carried-over
  answers no longer need to be routed to.
  """
  @spec mark_reviewed(t()) :: t()
  def mark_reviewed(%__MODULE__{} = s), do: %{s | pending_review: false}

  @spec pending_review?(t()) :: boolean()
  def pending_review?(%__MODULE__{pending_review: pending}), do: pending

  @doc """
  Records that the booker has confirmed the answers (Continue past the last
  question). Answers that validate are not yet confirmed: optional questions
  validate blank, and a multiple choice validates after its first choice.
  """
  @spec confirm(t()) :: t()
  def confirm(%__MODULE__{} = s), do: %{s | confirmed: true}

  @spec confirmed?(t()) :: boolean()
  def confirmed?(%__MODULE__{confirmed: confirmed}), do: confirmed

  @spec skipped?(t()) :: boolean()
  def skipped?(%__MODULE__{definitions: []}), do: true
  def skipped?(%__MODULE__{}), do: false

  @spec total(t()) :: non_neg_integer()
  def total(%__MODULE__{definitions: defs}), do: length(defs)

  @spec current_definition(t()) :: map() | nil
  def current_definition(%__MODULE__{definitions: defs, current_index: i}), do: Enum.at(defs, i)

  # A changed answer is no longer the one the booker confirmed, so it needs
  # confirming again; the same value sent twice changes nothing.
  @spec answer(t(), String.t(), any()) :: t()
  def answer(%__MODULE__{} = s, id, value) do
    %{
      s
      | answers: Map.put(s.answers, id, value),
        touched: MapSet.put(s.touched, id),
        errors: Map.delete(s.errors, id),
        confirmed: s.confirmed and Map.get(s.answers, id) == value
    }
  end

  @doc """
  Answers a question made of checkboxes with one of them clicked: adds
  `choice` to the answer the state holds, or takes it off again. An id the
  definitions do not carry, or a question without checkboxes, changes nothing.
  """
  @spec toggle(t(), String.t(), any()) :: t()
  def toggle(%__MODULE__{} = s, id, choice) do
    current = Map.get(s.answers, id)

    case Enum.find(s.definitions, &(&1["id"] == id)) do
      %{"type" => "note"} -> answer(s, id, toggle_note(current, choice))
      %{"type" => "multi_select"} -> answer(s, id, toggle_option(current || [], choice))
      _no_checkboxes -> s
    end
  end

  # A note is one checkbox, whose answer is the acknowledgement or none.
  defp toggle_note(%{"confirmed" => true}, _acknowledgement), do: nil
  defp toggle_note(_unconfirmed, acknowledgement), do: acknowledgement

  defp toggle_option(ticked, option) do
    if option in ticked, do: List.delete(ticked, option), else: [option | ticked]
  end

  @spec next(t()) :: {:ok, t()} | {:error, t()}
  def next(%__MODULE__{definitions: []} = s), do: {:error, s}

  def next(%__MODULE__{} = s) do
    case validate_current(s) do
      {:ok, normalised} ->
        current_id = current_definition(s)["id"]

        s = %{
          s
          | answers: Map.put(s.answers, current_id, normalised),
            errors: Map.delete(s.errors, current_id)
        }

        {:ok, %{s | current_index: min(s.current_index + 1, length(s.definitions) - 1)}}

      {:error, msg} ->
        current_id = current_definition(s)["id"]
        {:error, %{s | errors: Map.put(s.errors, current_id, msg)}}
    end
  end

  @spec prev(t()) :: t()
  def prev(%__MODULE__{current_index: 0} = s), do: s
  def prev(%__MODULE__{} = s), do: %{s | current_index: s.current_index - 1}

  @spec validate_all(t()) :: {:ok, map()} | {:error, %{String.t() => String.t()}}
  def validate_all(%__MODULE__{definitions: defs, answers: ans}),
    do: CustomFields.validate_answers(defs, ans)

  defp validate_current(%__MODULE__{} = s) do
    case current_definition(s) do
      nil -> {:error, "No question to validate"}
      d -> CustomFields.validate_answer(Map.get(s.answers, d["id"]), d)
    end
  end

  defp position(%{"position" => p}), do: p || 0
  defp position(%{position: p}), do: p || 0
  defp position(_field), do: 0
end
