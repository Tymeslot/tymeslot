defmodule TymeslotWeb.Dashboard.ThemeSettings.BookingTextForm do
  @moduledoc """
  Dashboard form for the booking page's introductory heading, greeting and
  instruction.

  The wording is stored on the profile, or on the booking page whose tab is
  open, and applies to every theme, so this form spells out what a single
  heading replaces in each of them: the themes open differently by default, and
  an organiser editing one field needs to see every sentence it displaces.

  The defaults it shows and seeds are the lines a guest would read, so they are
  in the host's form of address for guests (`GuestAddress`), while the form's
  own labels address the host.

  ## Saving

  Every change persists on its own; there is no save button. Text edits autosave
  on a debounce, and the switch persists immediately. `:save_status` drives the
  indicator, mirroring the meeting-type editor's vocabulary:

  | Atom        | Indicator copy            | When set                                        |
  |-------------|---------------------------|-------------------------------------------------|
  | `:idle`     | nothing                   | Nothing has changed yet this session.            |
  | `:saved`    | "All changes saved"       | Persist succeeded.                               |
  | `:incomplete`| "Complete the form to save" | A required line is blank mid-edit.            |
  | `:unsaved`  | "Unsaved changes"         | Validation rejected the edit, so nothing wrote.  |
  | `:throttled`| "Too many changes…"       | Rate limit hit; the edit is held and retried.    |
  | `:error`    | "Couldn't save changes"   | Unexpected persistence failure.                  |

  The rate limit behind `:throttled` is shared with every other theme-
  customisation write, so hitting it is rarely the host's own doing and the
  edit in hand is not theirs to lose: with no save button and a debounce that
  fires after they have stopped typing, dropping it would leave the last thing
  they wrote unwritten while the indicator promised otherwise. The params are
  therefore held and retried on a backoff until they land, a later edit
  replacing whatever is held.

  ## Turning the customisation off

  Switching off clears the three columns rather than parking them: the booking
  page goes back to the built-in, translated wording and no stale copy of an old
  heading survives in the database. Switching back on seeds the fields from the
  current defaults, which keeps the record valid at every instant. That matters
  more than it looks: with no save button, an "on but blank" state could never be
  written, so the switch would silently disagree with what was stored.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Changeset
  alias Phoenix.HTML.Form
  alias Tymeslot.AddressForm
  alias Tymeslot.BookingPages
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Profiles.InputValidation
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Themes.Catalog
  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Dashboard.Languages.TranslationStatus
  alias TymeslotWeb.Dashboard.ThemeSettingsComponent
  alias TymeslotWeb.Live.Dashboard.Shared.DashboardHelpers
  alias TymeslotWeb.Live.Scheduling.PreviewMode
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Themes.Shared.BookingText

  @text_fields [:booking_heading, :booking_greeting, :booking_instruction]

  # Backoff before a held save is retried. The shared bucket allows 150 writes
  # per five minutes, so a retry every five seconds contributes at most 60 to a
  # window: quick enough to write the edit soon after the bucket clears, sparse
  # enough that the retry cannot keep it saturated by itself.
  @retry_after_ms 5_000

  @impl Phoenix.LiveComponent
  # A retry the component scheduled for itself; it carries no profile, so it
  # cannot go through the ordinary update path.
  def update(%{retry_save: true}, socket), do: {:ok, retry(socket)}

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:preview_token, fn -> System.system_time() end)
      |> assign_new(:save_status, fn -> :idle end)
      |> assign_new(:pending_params, fn -> nil end)
      |> assign_new(:retry_scheduled?, fn -> false end)
      |> assign_form(ProfileSchema.booking_text_changeset(assigns.profile, %{}))

    {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :translation_status,
        TranslationStatus.build(
          assigns.profile,
          :booking_texts,
          translation_kind(assigns.profile),
          translation_record(assigns.profile),
          paths: text_paths()
        )
      )

    ~H"""
    <div id={@id} class="mt-16">
      <.section_header
        icon="hero-chat-bubble-bottom-center-text"
        title={dgettext("dashboard_appearance", "Booking Page Text")}
      />

      <div class="mb-10 max-w-2xl">
        <p class="text-xl text-tymeslot-500 font-medium leading-relaxed">
          {dgettext(
            "dashboard_appearance",
            "Replace the wording that introduces you at the top of your booking page. Applies to every theme."
          )}
        </p>
      </div>

      <div class="grid grid-cols-1 lg:grid-cols-2 gap-10">
        <%!-- `phx-submit` exists only so pressing Enter in a field flushes the
             pending debounce instead of reloading the page; the change handler
             is what normally saves. --%>
        <.card padding={:lg}>
          <.form
            for={@form}
            id={"#{@id}-form"}
            phx-change="save"
            phx-submit="save"
            phx-target={@myself}
            class="space-y-6"
            novalidate
          >
            <TranslationStatus.strip status={@translation_status} />

            <.setting_row
              id={"#{@id}-enabled"}
              control={:switch}
              label={dgettext("dashboard_appearance", "Use my own wording")}
              description={
                dgettext(
                  "dashboard_appearance",
                  "Turn this off to go back to the built-in text, which is translated into every language Tymeslot supports. Your own wording is discarded."
                )
              }
              checked={enabled?(@form)}
              on_change="toggle_enabled"
              target={@myself}
            />

            <%!-- The switch is a button, not a form control, so the flag needs
               a field of its own to travel with the submitted form. --%>
            <input
              type="hidden"
              name={@form[:booking_text_enabled].name}
              value={to_string(enabled?(@form))}
            />

            <%!-- Disabled rather than hidden, so the section keeps its shape
               and the organiser can still read what the switch controls. A
               disabled input submits nothing, which is what stops the empty
               fields from being validated as missing while the
               customisation is off. --%>
            <div class={["space-y-6", not enabled?(@form) && "opacity-60"]}>
              <.input
                field={@form[:booking_heading]}
                type="text"
                required={enabled?(@form)}
                disabled={not enabled?(@form)}
                phx-debounce="600"
                maxlength={Constraints.booking_heading_max_length()}
                label={dgettext("dashboard_appearance", "Heading")}
                placeholder={default_heading(current_theme_key(@profile), @profile)}
              >
                <:label_suffix>
                  <TranslationStatus.mark status={@translation_status} path="booking_heading" />
                </:label_suffix>
              </.input>

              <.input
                field={@form[:booking_greeting]}
                type="text"
                disabled={not enabled?(@form)}
                phx-debounce="600"
                maxlength={Constraints.booking_welcome_line_max_length()}
                label={dgettext("dashboard_appearance", "Greeting")}
                placeholder={placeholder_for(:booking_greeting, @profile)}
              >
                <:label_suffix>
                  <TranslationStatus.mark status={@translation_status} path="booking_greeting" />
                </:label_suffix>
              </.input>

              <.input
                field={@form[:booking_instruction]}
                type="text"
                disabled={not enabled?(@form)}
                phx-debounce="600"
                maxlength={Constraints.booking_welcome_line_max_length()}
                label={dgettext("dashboard_appearance", "Instruction")}
                placeholder={placeholder_for(:booking_instruction, @profile)}
              >
                <:label_suffix>
                  <TranslationStatus.mark status={@translation_status} path="booking_instruction" />
                </:label_suffix>
              </.input>

              <.info_box variant={:info}>
                <p class="font-bold mb-2">
                  {dgettext("dashboard_appearance", "Your heading replaces:")}
                </p>
                <ul class="space-y-1">
                  <li :for={{theme_name, theme_key} <- heading_defaults()}>
                    <span class="font-semibold">{theme_name}</span>
                    <span class="text-tymeslot-500">
                      &ldquo;{default_heading(theme_key, @profile)}&rdquo;
                    </span>
                    <span :if={theme_key == current_theme_key(@profile)} class="text-turquoise-600">
                      {dgettext("dashboard_appearance", "(your current theme)")}
                    </span>
                  </li>
                </ul>
              </.info_box>

              <p class="text-token-sm text-tymeslot-500">
                {dgettext(
                  "dashboard_appearance",
                  "Your own wording is shown in every language unless you translate it under Languages. The built-in text is always translated."
                )}
              </p>
            </div>

            <div class="flex justify-end pt-2 min-h-6">
              <.save_indicator status={@save_status} />
            </div>
          </.form>
        </.card>

        <div class="space-y-3">
          <p class="text-token-sm font-bold text-tymeslot-600 uppercase tracking-wider">
            {dgettext("dashboard_appearance", "Live Preview")}
          </p>
          <%= if preview_url = preview_url(@profile, @preview_token) do %>
            <iframe
              src={preview_url}
              title={dgettext("dashboard_appearance", "Booking page preview")}
              class="w-full h-[600px] rounded-token-2xl border-2 border-tymeslot-100 bg-tymeslot-50"
              loading="lazy"
            ></iframe>
            <p class="text-token-sm text-tymeslot-500">
              {dgettext("dashboard_appearance", "The preview updates as your changes are saved.")}
            </p>
          <% else %>
            <.empty_state
              icon="hero-eye-slash"
              variant={:dashed}
              title={dgettext("dashboard_appearance", "No preview yet")}
              description={
                dgettext(
                  "dashboard_appearance",
                  "Pick a username for your booking page to see it here."
                )
              }
            />
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp text_paths, do: Enum.map(@text_fields, &Atom.to_string/1)

  # On a booking page's tab the texts are the page's, so are their
  # translations.
  defp translation_kind(%{booking_page: %BookingPageSchema{}}), do: :booking_page
  defp translation_kind(_profile), do: :profile

  defp translation_record(%{booking_page: %BookingPageSchema{} = page}), do: page
  defp translation_record(profile), do: profile

  attr :status, :atom, required: true

  defp save_indicator(assigns) do
    ~H"""
    <div class="flex items-center gap-1.5 text-token-sm" aria-live="polite">
      <%= case @status do %>
        <% :saved -> %>
          <.icon name="hero-check-circle-mini" class="w-4 h-4 text-green-500" />
          <span class="text-tymeslot-500">
            {dgettext("dashboard_appearance", "All changes saved")}
          </span>
        <% :incomplete -> %>
          <.icon name="hero-information-circle-mini" class="w-4 h-4 text-tymeslot-400" />
          <span class="text-tymeslot-500">
            {dgettext("dashboard_appearance", "Complete the form to save")}
          </span>
        <% :unsaved -> %>
          <.icon name="hero-arrow-path-mini" class="w-4 h-4 text-amber-500" />
          <span class="text-amber-500">{dgettext("dashboard_appearance", "Unsaved changes")}</span>
        <% :throttled -> %>
          <.icon name="hero-arrow-path-mini" class="w-4 h-4 text-amber-500 animate-spin" />
          <span class="text-amber-500">
            {dgettext("dashboard_appearance", "Too many changes - saving shortly…")}
          </span>
        <% :error -> %>
          <.icon name="hero-exclamation-triangle-mini" class="w-4 h-4 text-red-500" />
          <span class="text-red-500">
            {dgettext("dashboard_appearance", "Couldn't save changes")}
          </span>
        <% _idle -> %>
      <% end %>
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event("save", %{"profile_schema" => params}, socket) do
    {:noreply, persist(socket, params)}
  end

  # Off clears the wording, on seeds it from the defaults currently in force.
  # Both are written straight away rather than staged, because the switch has no
  # save button behind it: whatever it shows has to be what is stored.
  def handle_event("toggle_enabled", _params, socket) do
    turning_on = not enabled?(socket.assigns.form)

    params =
      socket.assigns.profile
      |> text_params(turning_on)
      |> Map.put("booking_text_enabled", turning_on)

    {:noreply, persist(socket, params)}
  end

  # Clearing is what "reset to default" means at the storage layer: with the
  # columns null, every theme falls back to its own translated wording.
  defp text_params(_profile, false), do: Map.new(@text_fields, &{to_string(&1), nil})

  # Seeded from the defaults on the way back on, so the record is valid the
  # instant the switch flips. Anything already stored wins, which only happens
  # for a profile whose columns predate the switch.
  defp text_params(profile, true) do
    Map.new(@text_fields, fn field ->
      {to_string(field), Map.get(profile, field) || default_for(field, profile)}
    end)
  end

  defp default_for(:booking_heading, profile),
    do: default_heading(current_theme_key(profile), profile)

  # The greeting and the instruction seed from the current theme's own line,
  # blank included: a voice may say nothing for either (Paper greets nobody,
  # Folio gives no instruction), and switching the customisation on must not
  # put a line back on its page. Both are optional, so a blank seed saves.
  defp default_for(:booking_greeting, profile) do
    as_guest_reads(profile, fn ->
      BookingText.seed_greeting(name(profile), current_theme_key(profile))
    end)
  end

  defp default_for(:booking_instruction, profile) do
    as_guest_reads(profile, fn ->
      BookingText.default_instruction(current_theme_key(profile))
    end)
  end

  # The shared wording, shown only as a placeholder: a hint at what the line
  # is for, which the organiser may leave blank.
  defp placeholder_for(:booking_greeting, profile),
    do: as_guest_reads(profile, fn -> BookingText.seed_greeting(name(profile)) end)

  defp placeholder_for(:booking_instruction, profile),
    do: as_guest_reads(profile, fn -> BookingText.default_instruction() end)

  defp default_heading(theme_key, profile),
    do: as_guest_reads(profile, fn -> BookingText.default_heading(theme_key, name(profile)) end)

  defp as_guest_reads(profile, fun),
    do: AddressForm.with_form(GuestAddress.of_profile(profile), fun)

  # Clearing on the way in is what makes a newer edit replace a held one: this
  # attempt supersedes it, and only a throttle puts anything back.
  defp persist(socket, params) do
    socket = assign(socket, :pending_params, nil)

    with :ok <- check_rate_limit(socket),
         {:ok, sanitized} <- sanitize(params, socket) do
      save(socket, sanitized)
    else
      {:error, :rate_limited, _message} ->
        hold(socket, params)

      {:error, field_errors} ->
        socket
        |> assign_form(invalid_changeset(socket, params, field_errors))
        |> assign(:save_status, :unsaved)
    end
  end

  defp hold(socket, params) do
    socket
    |> schedule_retry()
    |> assign(pending_params: params, save_status: :throttled)
  end

  # One timer at a time: a host still typing while throttled would otherwise
  # stack one per keystroke, and each would spend a check of the very bucket
  # that is full. The flag clears when the retry arrives, so a retry that is
  # throttled again schedules the next one on its way back through here.
  defp schedule_retry(%{assigns: %{retry_scheduled?: true}} = socket), do: socket

  defp schedule_retry(socket) do
    send_update_after(__MODULE__, [id: socket.assigns.id, retry_save: true], @retry_after_ms)
    assign(socket, :retry_scheduled?, true)
  end

  defp retry(%{assigns: %{pending_params: nil}} = socket),
    do: assign(socket, :retry_scheduled?, false)

  defp retry(%{assigns: %{pending_params: params}} = socket) do
    socket
    |> assign(:retry_scheduled?, false)
    |> persist(params)
  end

  # The three lines are organiser-authored prose bound for a public page, so
  # they go through the shared plain-text sanitiser before the changeset sees
  # them: encoding integrity, null bytes and security logging are not things a
  # changeset can check. The cap stays in the changeset, where it has a
  # translated error.
  defp sanitize(params, socket) do
    InputValidation.validate_booking_text(params,
      metadata: DashboardHelpers.get_security_metadata(socket)
    )
  end

  defp check_rate_limit(socket) do
    case RateLimiter.check(:theme_customization, socket.assigns.profile.user_id) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, :rate_limited, message}
    end
  end

  defp invalid_changeset(socket, params, field_errors) do
    changeset = ProfileSchema.booking_text_changeset(socket.assigns.profile, params)

    field_errors
    |> Enum.reduce(changeset, fn {field, message}, acc ->
      Changeset.add_error(acc, field, message)
    end)
    |> Map.put(:action, :insert)
  end

  defp save(socket, params) do
    case persist_booking_text(socket.assigns.profile, params) do
      {:ok, profile} ->
        notify_profile_updated(profile)

        socket
        |> assign(:profile, profile)
        # A new token reloads the iframe, which renders the saved wording; the
        # preview reads persisted state, not the form.
        |> assign(:preview_token, System.system_time())
        |> assign(:save_status, :saved)
        |> assign_form(ProfileSchema.booking_text_changeset(profile, %{}))

      # The page's tab is open on a page deleted meanwhile, say in another tab.
      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_appearance", "This booking page no longer exists."))
        push_patch(socket, to: ThemeSettingsComponent.theme_path(nil))

      {:error, changeset} ->
        reject(socket, changeset)
    end
  end

  # On a booking page's tab this form holds the owner's profile as the page
  # presents it, and the texts are the page's: they are written to the page,
  # and the dashboard's own profile is neither written nor told.
  defp persist_booking_text(%{booking_page: %BookingPageSchema{} = page} = profile, params) do
    case BookingPages.update_booking_text(page, params) do
      {:ok, page} ->
        {:ok, BookingPages.apply_to_profile(profile, page)}

      {:error, :not_found} = not_found ->
        not_found

      {:error, page_changeset} ->
        {:error,
         with_page_errors(ProfileSchema.booking_text_changeset(profile, params), page_changeset)}
    end
  end

  defp persist_booking_text(profile, params), do: Profiles.update_booking_text(profile, params)

  # The form renders a profile changeset. The page ran the same rules on the
  # same params, so that changeset already holds the page's validation errors;
  # anything only the page's write hit is carried over too, so a failed save
  # never shows as an error-free form.
  defp with_page_errors(changeset, page_changeset) do
    (page_changeset.errors -- changeset.errors)
    |> Enum.reduce(changeset, fn {field, {message, opts}}, acc ->
      Changeset.add_error(acc, field, message, opts)
    end)
    |> Map.put(:action, page_changeset.action)
  end

  defp notify_profile_updated(%{booking_page: %BookingPageSchema{}}), do: :ok
  defp notify_profile_updated(profile), do: send(self(), {:profile_updated, profile})

  # A field emptied on the way to retyping it is work in progress, not a
  # failure: autosave sees the blank as soon as the debounce fires, and
  # colouring it red mid-edit reads as though something broke. Leaving the
  # changeset without an `:action` is what keeps the inline error hidden, and
  # nothing is written either way. Any other failure (a cap, a rejected
  # encoding) is a real problem and stays visible.
  defp reject(socket, changeset) do
    if blank_required_only?(changeset) do
      socket
      |> assign_form(Map.put(changeset, :action, nil))
      |> assign(:save_status, :incomplete)
    else
      socket
      |> assign_form(Map.put(changeset, :action, :insert))
      |> assign(:save_status, :unsaved)
    end
  end

  defp blank_required_only?(%Changeset{errors: []}), do: false

  defp blank_required_only?(%Changeset{errors: errors}) do
    Enum.all?(errors, fn {_field, {_message, opts}} ->
      Keyword.get(opts, :validation) == :required
    end)
  end

  defp assign_form(socket, changeset), do: assign(socket, :form, to_form(changeset))

  defp enabled?(form), do: Form.normalize_value("checkbox", form[:booking_text_enabled].value)

  defp name(profile), do: Profiles.display_name(profile)

  defp current_theme_key(profile) do
    case Catalog.id_to_key(profile.booking_theme) do
      {:ok, key} -> key
      {:error, _reason} -> Catalog.default_key()
    end
  end

  # One entry per selectable theme so the organiser sees every sentence a custom
  # heading displaces, not only the one their current theme happens to show.
  # Ordered by id so the list does not reshuffle between renders.
  defp heading_defaults do
    Catalog.active()
    |> Enum.sort_by(fn {_key, facts} -> facts.id end)
    |> Enum.map(fn {key, facts} -> {facts.name, key} end)
  end

  defp preview_url(%{user_id: user_id} = profile, token) when is_integer(user_id) do
    case BookingPages.public_address(profile) do
      address when is_binary(address) -> PreviewMode.owner_path(address, user_id) <> "&t=#{token}"
      _no_address -> nil
    end
  end

  defp preview_url(_profile, _token), do: nil
end
