defmodule TymeslotWeb.Themes.Shared.Voice do
  @moduledoc """
  A theme's own wording of the booking lines every theme shares.

  `BookingText`, `ConfirmationText`, `BookingLabels` and
  `BookingErrorMessage` decide which line a page shows, as do the shared
  `SlotList`, `WeekGrid` and custom-question inputs for their own lines
  (each takes a `theme_key` attribute); a theme's voice only words it. Each of those modules asks the rendering theme's voice first
  (`line/4`) and keeps the shared wording when the theme has no voice or the
  voice leaves the line alone. A theme names its voice with
  `use TymeslotWeb.Themes.Core.Theme, voice: MyTheme.Voice`.

  A voice implements `c:text/2`: given a key and its bindings, the line in
  the theme's words, or `nil` to keep the shared one. Each line is a literal
  `dpgettext("booking_voice", "<theme key>", "...")` call, so extraction
  finds it and two themes' wordings of one line never share a msgid:

      @impl TymeslotWeb.Themes.Shared.Voice
      def text(:submit, _bindings), do: dpgettext("booking_voice", "studio", "book")

      def text(:heading_named, %{name: name}),
        do: dpgettext("booking_voice", "studio", "book time with %{name}", name: name)

      def text(_key, _bindings), do: nil

  The keys are a closed set, one per line the shared modules produce; asking
  for any other raises `ArgumentError`. A line may use only its key's
  bindings:

  | Key | Bindings | Shared wording |
  |---|---|---|
  | `:heading` | none | "Let's Connect!" (a `:generic` heading style, or no name) |
  | `:heading_named` | `name` | "Schedule with %{name}" (a `:named` heading style) |
  | `:greeting` | `name` | "Hi! I'm %{name}." |
  | `:instruction` | none | "Pick an option to get started." |
  | `:held_message` | `name` | "%{name}, your request has been sent." |
  | `:held_message_named` | `name`, `organizer_name` | "%{name}, your request to %{organizer_name} has been sent." |
  | `:organizer_fragment` | `name` | "with %{name}" |
  | `:check_inbox` | none | "Check your inbox" (the headline while the booking waits for the attendee to confirm their email) |
  | `:check_inbox_message` | `email`, `by_deadline` | "We have sent a link to %{email}. Click it by %{by_deadline} to confirm your booking. Until then the time is held for you." (`by_deadline` is the date and time on the attendee's clock, led by its article where the language puts one there: `LocaleFormat.with_article/3`) |
  | `:check_inbox_message_seat` | `email`, `by_deadline` | "We have sent a link to %{email}. Click it by %{by_deadline} to confirm your booking. Until then your place is held for you." (the same sentence for a seat on a group meeting, whose place is held rather than the time) |
  | `:submit` | none | the theme's own label for an ordinary booking |
  | `:submit_paid` | none | "Continue to payment" (a paid meeting type: the checkout follows the submit) |
  | `:submit_request` | none | "Request meeting" |
  | `:submit_request_reschedule` | none | "Request new time" |
  | `:submit_reschedule` | none | "Reschedule Meeting" |
  | `:slot_taken` | none | "This time slot is no longer available. Please select a different time." (the notice when the time was booked meanwhile) |
  | `:slot_heading` | none | "Available Times" (`SlotList`'s heading, and the screen-reader status of both `SlotList` and `WeekGrid` once times are shown) |
  | `:slot_prompt` | none | "Please select a date to see available times" (`SlotList` before a day is chosen, shown and announced) |
  | `:month_empty` | none | "No times available this month" (in place of the prompt when no day of the month on show is free) |
  | `:week_empty` | none | "No times available this week" (in place of the prompt when no day of the week on show is free) |
  | `:select_prompt` | none | "Select…" (a single-select question's empty choice) |
  | `:answer_yes` | none | "Yes" (a yes/no question) |
  | `:answer_no` | none | "No" (a yes/no question) |
  | `:acknowledge` | none | "I acknowledge the above" (a note question's checkbox) |

  So `c:text/2` has three answers: `nil` keeps the shared wording, a string
  is the theme's wording, and `""` says nothing: the line is dropped where it
  is optional. Only the `:greeting` and the `:instruction` are optional
  (`BookingText`); every other line must be said. A `""` must not depend on
  the bindings, as the dashboard asks a `:greeting` with an empty name to
  learn whether the theme greets at all (`BookingText.seed_greeting/2`).

  The organiser's own wording (`booking_text_enabled`) still wins over any
  voice, as it wins over the shared wording, and seeds from the voice's
  lines, `""` included.
  """

  alias Tymeslot.Themes.Catalog
  alias TymeslotWeb.Themes.Core.ThemeInfo

  @doc """
  The line for `key` in the theme's words, `nil` to keep the shared wording,
  or `""` to say nothing for an optional line.
  """
  @callback text(key :: atom(), bindings :: map()) :: String.t() | nil

  @keys %{
    heading: [],
    heading_named: [:name],
    greeting: [:name],
    instruction: [],
    held_message: [:name],
    held_message_named: [:name, :organizer_name],
    organizer_fragment: [:name],
    check_inbox: [],
    check_inbox_message: [:email, :by_deadline],
    check_inbox_message_seat: [:email, :by_deadline],
    submit: [],
    submit_paid: [],
    submit_request: [],
    submit_request_reschedule: [],
    submit_reschedule: [],
    slot_taken: [],
    slot_heading: [],
    slot_prompt: [],
    month_empty: [],
    week_empty: [],
    select_prompt: [],
    answer_yes: [],
    answer_no: [],
    acknowledge: []
  }

  @doc "Every key a voice may word, sorted."
  @spec keys() :: [atom()]
  def keys, do: @keys |> Map.keys() |> Enum.sort()

  @doc "The bindings the line for `key` receives. Raises for a key outside the set."
  @spec bindings(atom()) :: [atom()]
  def bindings(key), do: Map.fetch!(@keys, check_key!(key))

  @doc "The voice of the theme with catalogue key `theme_key`, or `nil`."
  @spec of(atom() | nil) :: module() | nil
  def of(nil), do: nil

  def of(theme_key) when is_atom(theme_key) do
    case Catalog.key_to_id(theme_key) do
      {:ok, id} -> ThemeInfo.get_voice(id)
      {:error, _unknown} -> nil
    end
  end

  @doc """
  The line for `key`: `voice`'s wording when it has one, else `shared.()`,
  the shared wording, which is only computed when it is needed.
  """
  @spec line(module() | nil, atom(), map(), (-> String.t())) :: String.t()
  def line(voice, key, bindings, shared) when is_function(shared, 0) do
    check_key!(key)

    case voice && voice.text(key, bindings) do
      text when is_binary(text) -> text
      _no_wording -> shared.()
    end
  end

  defp check_key!(key) when is_map_key(@keys, key), do: key

  defp check_key!(key) do
    raise ArgumentError,
          "#{inspect(key)} is not a voice key; the keys are #{inspect(keys())}"
  end
end
