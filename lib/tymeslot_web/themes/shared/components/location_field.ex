defmodule TymeslotWeb.Themes.Shared.Components.LocationField do
  @moduledoc """
  Shared "where shall we meet?" picker for scheduling themes.

  Renders the meeting type's locations as a horizontal row of toggles, each
  with its kind's icon, and beneath it the chosen option's detail. Only the
  chosen option's detail is shown: a row of toggles has no room for an
  address on every one. Follow-up questions appear under the row when the
  chosen location asks them: which video provider, as a second row of
  toggles, when a video location offers several; which venue, as a list with
  each venue's address beneath its name, when an in-person location offers
  several; and a number input when a phone location asks the booker for
  theirs.

  An in-person location's detail is its one venue's name and address, or,
  with no venue, the note that the address is arranged after booking
  (`arranged_note/1`). A reschedule that keeps the meeting where it is
  (`kept_location`) states the meeting's own location instead: its address,
  or the note when its address is still to be arranged. `stated_location/1` renders the same for a meeting
  type whose single in-person location asks nothing, so the booker still
  learns where the meeting is.

  The location row itself is left out when there is only one location, as
  happens for a single video location offering several providers: the
  provider row is then the whole question.

  All state lives in the parent LiveView (`location_options`,
  `selected_location_id`, `video_choices`, `selected_video_id`,
  `venue_choices`, `selected_venue_id`, `location_phone`, `location_error`);
  this component is purely presentational and forwards its events to the
  booking-step component via `phx-target`, which relays them to the
  LiveView.

  A venue's description may run over several lines, which themes keep with
  `white-space: pre-line`. It is therefore rendered flush against its
  `<span>` tags: any whitespace the template put around it would survive as
  a blank line above and below the address.

  The markup is theme-agnostic and ships no styling of its own. The
  `location-*` classes are styled like `guest-*`: shared structure in
  `assets/css/scheduling/shared/components/booking-fields.css`, each theme's
  look through tokens, and theme-specific rules (such as the selected option
  and the venue list) in the theme's own `booking-form.css`.

  Each toggle wraps a visually hidden native radio rather than being a
  button, because this is a single choice from a short list and the browser
  already gives that arrow-key navigation and a group role for free. They
  sit outside the booking `<form>` and post nothing: the choice is pushed as
  an event and read from socket state. Hidden fields post the choice with the
  booking form only so that a page that reconnects gets it back
  (`BookingLocation.restore/2`).
  """

  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.MeetingTypes.LocationOption
  alias TymeslotWeb.Components.CoreComponents.Icons
  alias TymeslotWeb.Helpers.LocationIcons

  attr :location_options, :list, required: true
  attr :selected_location_id, :string, default: nil
  attr :video_choices, :list, default: [], doc: "the chosen option's providers, when a video call"
  attr :selected_video_id, :integer, default: nil
  attr :venue_choices, :list, default: [], doc: "the chosen option's venues, when in person"
  attr :selected_venue_id, :integer, default: nil

  attr :kept_location, :map,
    default: nil,
    doc:
      "on a reschedule that keeps the meeting where it is, its stored " <>
        "`%{location: …, address_to_arrange: …}`"

  attr :location_phone, :string, default: ""
  attr :location_error, :string, default: nil
  attr :phone_required, :boolean, default: false
  attr :target, :any, required: true

  @spec location_field(map()) :: Phoenix.LiveView.Rendered.t()
  def location_field(assigns) do
    selected = Enum.find(assigns.location_options, &(&1.id == assigns.selected_location_id))

    in_person = match?(%LocationOption{kind: :in_person}, selected)
    kept = if in_person, do: assigns.kept_location

    assigns =
      assign(assigns,
        detail: detail_line(selected),
        in_person: in_person,
        kept: kept,
        arranged:
          if(kept, do: kept.address_to_arrange, else: in_person and assigns.venue_choices == [])
      )

    ~H"""
    <div class="location-field" data-testid="location-field">
      <input type="hidden" name="location_id" value={@selected_location_id} form="booking-form" />
      <input
        :if={@selected_video_id}
        type="hidden"
        name="location_video_id"
        value={@selected_video_id}
        form="booking-form"
      />
      <input
        :if={@selected_venue_id}
        type="hidden"
        name="location_venue_id"
        value={@selected_venue_id}
        form="booking-form"
      />

      <fieldset :if={length(@location_options) > 1} class="location-group">
        <legend class="location-field__label">
          {dgettext("booking", "Where shall we meet?")}
        </legend>

        <div class="location-options">
          <label
            :for={option <- @location_options}
            class={[
              "location-option",
              option.id == @selected_location_id && "location-option--selected"
            ]}
            data-testid="location-option"
            data-location-id={option.id}
          >
            <%!-- raw-input: radio hidden by .location-option__radio; the location option card around it is what the booker sees --%>
            <input
              type="radio"
              name="location_option"
              class="location-option__radio"
              value={option.id}
              checked={option.id == @selected_location_id}
              phx-click="select_location"
              phx-value-id={option.id}
              phx-target={@target}
            />
            <Icons.icon name={LocationIcons.icon(option.kind)} class="location-option__icon" />
            <span class="location-option__title">{option.label}</span>
          </label>
        </div>
      </fieldset>

      <fieldset
        :if={length(@video_choices) > 1}
        class="location-group location-group--video"
        data-testid="video-provider-field"
      >
        <legend class="location-field__label">
          {dgettext("booking", "Which video service?")}
        </legend>

        <div class="location-options">
          <label
            :for={choice <- @video_choices}
            class={[
              "location-option",
              choice.id == @selected_video_id && "location-option--selected"
            ]}
            data-testid="video-provider-option"
            data-video-integration-id={choice.id}
          >
            <%!-- raw-input: radio hidden by .location-option__radio; the video provider option card around it is what the booker sees --%>
            <input
              type="radio"
              name="location_video_provider"
              class="location-option__radio"
              value={choice.id}
              checked={choice.id == @selected_video_id}
              phx-click="select_video_provider"
              phx-value-id={choice.id}
              phx-target={@target}
            />
            <Icons.icon name={LocationIcons.icon(:video)} class="location-option__icon" />
            <span class="location-option__title">{choice.name}</span>
          </label>
        </div>
      </fieldset>

      <fieldset
        :if={@in_person and length(@venue_choices) > 1}
        class="location-group location-group--venues"
        data-testid="venue-field"
      >
        <legend class="location-field__label">
          {dgettext("booking", "Which location?")}
        </legend>

        <div class="location-venues">
          <label
            :for={venue <- @venue_choices}
            class={[
              "location-venue",
              venue.id == @selected_venue_id && "location-venue--selected"
            ]}
            data-testid="venue-option"
            data-venue-id={venue.id}
          >
            <%!-- raw-input: radio hidden by .location-option__radio; the venue card around it is what the booker sees --%>
            <input
              type="radio"
              name="location_venue"
              class="location-option__radio"
              value={venue.id}
              checked={venue.id == @selected_venue_id}
              phx-click="select_venue"
              phx-value-id={venue.id}
              phx-target={@target}
            />
            <span class="location-venue__name">{venue.name}</span>
            <span
              :if={venue.description}
              class="location-venue__description"
            >{venue.description}</span>
          </label>
        </div>
      </fieldset>

      <.venue_detail
        :if={@in_person and is_nil(@kept) and match?([_], @venue_choices)}
        venue={hd(@venue_choices)}
      />
      <p
        :if={@kept && !@kept.address_to_arrange && @kept.location}
        class="location-field__detail"
        data-testid="location-kept"
      >
        {@kept.location}
      </p>
      <.arranged_note :if={@arranged} />

      <p :if={@detail} class="location-field__detail" data-testid="location-detail">
        {@detail}
      </p>

      <%!-- The number belongs to the booking form, which brings it back after
           a reconnect as it stands in the field, and has a `phx-change` of
           its own, which carries it on every input event. A bare `phx-keyup`
           would miss a value that arrives without keystrokes, which is
           exactly how a pasted or autofilled number arrives, and the booking
           would then be refused for a number the booker can see in the
           field. --%>
      <div :if={@phone_required} class="location-phone">
        <label class="location-phone__label" for="location-phone-input">
          {dgettext("booking", "Your phone number")}
        </label>
        <%!-- raw-input: every theme styles the phone box by .location-phone__input, which <.input> would move to the wrapper; its label is the form's own --%>
        <input
          type="tel"
          id="location-phone-input"
          name="location_phone"
          class="location-phone__input"
          value={@location_phone}
          placeholder="+44 7700 900123"
          autocomplete="tel"
          form="booking-form"
          phx-change="location_phone_change"
          phx-target={@target}
          phx-debounce="300"
          aria-invalid={@location_error && "true"}
          aria-describedby={@location_error && "location-error"}
          data-testid="location-phone"
        />
      </div>

      <p
        :if={@location_error}
        id="location-error"
        class="location-field__error"
        data-testid="location-error"
      >
        {@location_error}
      </p>
    </div>
    """
  end

  attr :option, :map, required: true, doc: "the single in-person `LocationOption`"
  attr :venue_choices, :list, default: []

  @doc """
  A single in-person location, stated rather than chosen: its label, and
  beneath it its venue's name and address, or the note that the address is
  arranged after booking.
  """
  @spec stated_location(map()) :: Phoenix.LiveView.Rendered.t()
  def stated_location(assigns) do
    ~H"""
    <div class="location-field location-stated" data-testid="location-stated">
      <p class="location-stated__title">
        <Icons.icon name={LocationIcons.icon(@option.kind)} class="location-option__icon" />
        <span>{@option.label}</span>
      </p>
      <.venue_detail :if={match?([_], @venue_choices)} venue={hd(@venue_choices)} />
      <.arranged_note :if={@venue_choices == []} />
    </div>
    """
  end

  attr :class, :string, default: nil

  @doc """
  The note for an in-person location with no venue: the address comes after
  booking. Rendered on the booking step and on the confirmation.
  """
  @spec arranged_note(map()) :: Phoenix.LiveView.Rendered.t()
  def arranged_note(assigns) do
    ~H"""
    <p class={["location-field__note", @class]} data-testid="location-arranged-note">
      {dgettext("booking", "The address will be arranged with you after booking.")}
    </p>
    """
  end

  attr :venue, :map, required: true

  defp venue_detail(assigns) do
    ~H"""
    <div class="location-field__detail location-field__venue" data-testid="location-detail">
      <span class="location-field__venue-name">{@venue.name}</span>
      <span
        :if={@venue.description}
        class="location-field__venue-description"
      >{@venue.description}</span>
    </div>
    """
  end

  # The line under the toggles for the chosen option: what the booker needs
  # to know about it. A video option deliberately shows nothing, because its
  # join link does not exist until the booking is made, and an in-person
  # option's detail is its venue or the arranged-after-booking note, rendered
  # above.
  defp detail_line(%LocationOption{kind: :video}), do: nil
  defp detail_line(%LocationOption{kind: :in_person}), do: nil

  defp detail_line(%LocationOption{kind: :phone, collect_from_guest: true}),
    do: dgettext("booking", "We'll call you")

  defp detail_line(%LocationOption{details: details})
       when is_binary(details) and details != "",
       do: details

  defp detail_line(_option_or_nil), do: nil
end
