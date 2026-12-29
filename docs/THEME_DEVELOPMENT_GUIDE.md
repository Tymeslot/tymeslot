# Theme Development Guide

This guide explains how to create new themes for Tymeslot.

## Start from a story

A booking theme is a persona's story, and the story may change the journey itself, not only its look. Before any file, write the theme's **persona sheet**: who the organiser is, the sentence they would say about how they want to be booked, and the journey, look, options and voice that follow from it. Design follows the persona. A new theme does not reach for the classic five moments (`steps:`) by default: choose the flow, the entry point and the time view the story asks for, and use the classic journey only when the story is the classic one.

One sheet per theme lives at `docs/themes/<key>.md`; the shipped ones are the examples: [Quill](themes/quill.md), [Rhythm](themes/rhythm.md), [Paper](themes/paper.md) and [Folio](themes/folio.md). The theme's `story:` and `axes:` (on `use TymeslotWeb.Themes.Core.Theme`) are the sheet's, word for word: `persona_sheets_test.exs` fails for a shipped theme without a sheet, for a sheet whose story or axes differ from its theme module's, and for a sheet this guide does not link. The same sentence is the theme's story in onboarding ("Which of these sounds like you?") and on the marketing site.

### The seven axes

Every theme takes one value on each axis. Two themes that share most values tell the same story, whatever their colours. The values are the ones `TymeslotWeb.Themes.Core.Axes.values/1` accepts, and `use TymeslotWeb.Themes.Core.Theme` refuses any other at compile time. A persona that needs a value no axis has adds it to `Axes` and to this table in the same commit; `persona_sheets_test.exs` holds the table to `Axes`.

<!-- axes:start -->
| Axis | Values | What it decides |
|---|---|---|
| `flow` | `paged_wizard`, `two_screen`, `continuous`, `conversation`, `time_first` | How the moments meet the screen: one per screen, two working screens, one scrolling page, a conversation, or the free times first |
| `entry` | `meeting_type_first`, `time_first`, `person_first`, `questions_first` | What a visitor meets first |
| `spatial` | `centred_card`, `wide_card`, `split_card`, `split_screen`, `full_bleed_editorial`, `mobile_first_stack`, `chat_column`, `typographic_grid` | How the page is laid out |
| `time_view` | `month_grid`, `week_strip`, `week_grid`, `next_slots`, `agenda_index`, `day_chips` | How free times are shown |
| `conversion` | `none`, `atmosphere`, `bio_and_cover`, `host_video`, `work_samples` | What persuades a visitor to book |
| `voice` | `neutral`, `polished`, `evocative`, `personal`, `direct`, `brisk`, `terse`, `warm` | How the page speaks |
| `surface` | `glass`, `flat_light_card`, `flat_bold`, `editorial_print`, `utilitarian`, `brutalist`, `soft_bubbles` | What the page is made of |
<!-- axes:end -->

### The rubric

Two shipped themes must differ on at least three axes. It is a test, not a review habit: `test/tymeslot_web/themes/theme_rubric_test.exs` compares the axes of every pair of shipped themes (`ThemeTestMatrix.ids/0`) and fails under three, so a theme that drifts towards another fails the build. One pair is exempted by name, with its reason in the test: Quill and Rhythm differ on two axes (spatial and time view) until Rhythm's own voice lands, which makes three.

Check a new sheet before writing code: count the axes on which it differs from every shipped theme's sheet. Under three, change the journey, the look or the voice the story asks for until it passes, never only the colours: a theme that differs from another by its palette alone tells the same story.

### The persona sheet

Copy this into `docs/themes/<key>.md`, link it from the list above, and fill every section. The Story line is the theme's `story:` msgid exactly, after `> `; the Axes table gives one value per axis, in this order.

```markdown
# <Name>: <the persona in a few words>

## Persona

Who the organiser is, in one paragraph: their work, where their visitors come from and in what frame of mind, and what they find wrong with the shipped themes.

## Story

> The sentence the organiser would say about being booked, first person, in their own words.

## Journey

The navigator, the moments in order and the facts each collects, any fact a moment defaults instead of asking, and what the confirmation shows.

## Look

The spatial model, the surface, type, colour and motion. What it never does (another theme's surface, say).

## Options

The option groups the organiser gets, with their defaults.

## Voice

- **Tone:** how it sounds.
- **Rules:** what it always and never does.
- **Lines:** the heading, the meeting-type prompt, the time prompt, the details prompt, the button, the confirmation, the slot-taken message.

## Axes

<!-- axes:start -->
| Axis | Value |
|---|---|
| `flow` | `<value>` |
| `entry` | `<value>` |
| `spatial` | `<value>` |
| `time_view` | `<value>` |
| `conversion` | `<value>` |
| `voice` | `<value>` |
| `surface` | `<value>` |
<!-- axes:end -->

## Rubric

The closest shipped themes, each with the axes this one differs from it on (three at least).
```

## Architecture Overview

The theme system uses a centralized registry pattern that eliminates magic strings and provides type-safe theme access.

### Key Components

1. **Theme Catalog** (`Tymeslot.Themes.Catalog`) - Domain source of truth for theme *facts* (id, key, name, heading style, customisation spec, status)
2. **Theme Registry** (`TymeslotWeb.Themes.Core.Registry`) - Web layer; joins catalog facts to each theme's module, derived from the catalog key by convention
3. **Theme Behaviour** (`TymeslotWeb.Themes.Core.Behaviour`) - The contract a theme module fulfils; `use TymeslotWeb.Themes.Core.Theme` generates it
4. **SchedulingLive Macro** (`TymeslotWeb.Themes.Shared.SchedulingLive`) - Injects all common LiveView callbacks; a theme's `live.ex` is built on it
5. **Booking journey engine** (`TymeslotWeb.Themes.Shared.Journey`) - What a booking needs (facts), how a theme groups them into moments (its journey), how the moments meet the screen (its navigator), and the runtime every theme's booking runs on; there is no per-theme state machine
6. **Shared Context** (`TymeslotWeb.Themes.Shared.*`) - Shared helpers, handlers, and components
7. **Customisation spec** (`Tymeslot.ThemeCustomizations.Spec`) - Per-theme option groups, defaults, validation and CSS tokens; each Catalog entry names its spec module
8. **Dispatcher** (`TymeslotWeb.Themes.Core.Dispatcher`) - The LiveView every booking route hits; it resolves the theme's module through `ThemeInfo` (the Registry's definition) and delegates the LiveView callbacks to it
9. **Wrapper Components** (per-theme): the theme's background, layout and classes around the three parts of the shared `Shared.Components.ThemeShell` (the booker root, the chrome, the theme extensions)

## Quick Reference

### File Structure for a Theme

```
lib/tymeslot_web/themes/[theme_name]/
├── theme.ex                    # One `use TymeslotWeb.Themes.Core.Theme`
├── onboarding_preview.ex        # Optional: the theme in the onboarding wizard
├── scheduling/
│   ├── live.ex                 # Main LiveView (uses the SchedulingLive macro)
│   ├── wrapper.ex              # Background and wrapper classes around ThemeShell
│   └── components/
│       ├── overview_component.ex
│       ├── schedule_component.ex
│       ├── custom_questions_component.ex   # Renders the conditional :questions step
│       ├── booking_component.ex
│       └── confirmation_component.ex
├── meeting/
│   ├── reschedule.ex
│   ├── cancel.ex
│   └── cancel_confirmed.ex
├── poll/
│   └── voting.ex               # Poll voting page shell
└── payment/                    # Payment return page shells (Stripe success / cancel)
    ├── processing.ex
    └── cancelled.ex
```

> **No per-theme `state_machine.ex`.** The booking flow is the shared journey
> engine (`TymeslotWeb.Themes.Shared.Journey`); a theme declares its journey,
> or the classic five steps, on `use SchedulingLive`. See
> [Common Patterns](#common-patterns).
>
> **Payment return pages are shared.** `Shared.PaymentReturnLive.Processing` and `.Cancelled` serve `/themes/<key>/payment-processing/<id>` and `/themes/<key>/payment-cancelled/<id>` for every theme, assigning `:theme_id` from the slug so the layout loads the theme's own stylesheet. A theme only draws its shell, in `payment/processing.ex` and `payment/cancelled.ex`, around `Shared.PaymentReturnComponents`; it adds no route and no LiveView.
>
> **`meeting/`, `poll/` and `payment/` are optional.** A theme that names a `page_shell:` (Quick Start step 3) writes none of the six page modules: it gets them from `Shared.DefaultPages`.
>
> Themes may add their own internal structure beyond the above; Rhythm, for
> example, keeps a theme-local `shared/` directory (`organizer_header.ex`) for
> components reused only within that theme.

```
assets/css/scheduling/themes/[theme_name]/
├── theme.css                   # Main entry point (imports shared primitives + modules)
└── modules/
    ├── variables.css           # Design tokens (colors, spacing, typography)
    ├── base.css                # html, body, theme wrapper, root grid
    ├── iframe.css              # Theme-specific embed rules (shared ones: shared/embed.css)
    ├── typography.css          # Text styles with fluid clamp() sizes
    ├── video.css               # Video background (if supported)
    ├── overview.css            # Organizer profile + avatar
    ├── calendar.css            # Calendar grid + container queries
    ├── time-slots.css          # Time slot grid + container queries
    ├── schedule-header.css     # Schedule header + timezone selector
    ├── booking-form.css        # Booking form + container queries
    ├── custom-questions.css    # the theme's own part of the questions step (optional)
    ├── confirmation.css        # Confirmation + container queries
    └── language-switcher.css   # Language switcher (theme-specific treatment)
```

> Components every theme shares (preview and approval notices, the flash toast, polls, payment return pages, guest and location fields, the questions step's tiles and option cards, language switcher structure, slot list, timezone picker, week grid, default meeting pages) are not per-theme modules: their CSS lives in `assets/css/scheduling/shared/components/`, which each `theme.css` imports, and a theme styles them by defining the tokens each file lists in its header (see [Modular Structure](#modular-structure) and [Token contract](#token-contract)).

> The module breakdown is **per-theme, not canonical** — themes are free to split
> further. Quill (glassmorphism) splits its UI into `glass-card.css`, `buttons.css`,
> `animations.css`, `spinner.css`, `steps.css`, `timezone.css`, `meeting-details.css`,
> and `text-utilities.css`; Rhythm keeps a single `components.css`. Only the broad
> concerns above are common to both. The booking-form file is `booking-form.css`
> (not `booking.css`).

> **Never name a Tailwind utility in a theme selector** (`.text-3xl`, `.font-bold`, `.container`, `.hidden`, or a compound hook such as `.grid.grid-cols-7`). Theme modules are unlayered, so such a rule overrides that utility on every element of the booking page, shared and core components included. Put a theme or BEM class on the element (`quill-container`, `calendar-month-grid`, `step-label--current`) and style that; element selectors (`h1`) are fine.

### Behaviour Callbacks

Generated by `use TymeslotWeb.Themes.Core.Theme` (see Quick Start step 3):

```elixir
@callback live_view_module() :: module()
@callback metadata() :: %{preview_image: String.t(), description: String.t()}
@callback story() :: String.t()                              # the :story option, translated
@callback axes() :: keyword()                                # the :axes option, canonical order
@callback render_meeting_action(map(), atom()) :: Phoenix.LiveView.Rendered.t()
@callback render_poll_action(map()) :: Phoenix.LiveView.Rendered.t()
@callback render_payment_page(map(), :processing | :cancelled) :: Phoenix.LiveView.Rendered.t()
@callback onboarding_preview(map()) :: Phoenix.LiveView.Rendered.t()  # optional
@callback option_panels() :: %{module() => module()}      # the :option_panels option, default %{}
@callback voice() :: module() | nil                          # the :voice option, default nil
```

`onboarding_preview/1` draws the theme in the onboarding wizard (`:thumbnail` for the picker tile, `:card` for the live preview card around a shared `header` slot). It defaults to a generic mock; Quill, Rhythm, Paper and Folio implement it in `themes/<theme>/onboarding_preview.ex` with the helpers in `TymeslotWeb.OnboardingLive.PreviewParts`. Both variants draw with a colour map (`primary`, `accent`, `background`, `surface`, `text`, `text_secondary`) that `PreviewParts.colors/1` reads from the theme's resolved `tokens/2`, so a preview follows whatever the spec resolves; a colour the tokens leave out falls back to a neutral default. The colour row beside it lists the spec's `onboarding_choices/0`, each name translated through the `dashboard_appearance` domain as the dashboard's panels translate it, and is hidden when that is `nil`.

`option_panels/0` maps each of the theme's own option groups to its dashboard panel (`use TymeslotWeb.Themes.Core.Theme, ..., option_panels: %{MyGroup => MyPanel}`); the shared groups have built-in panels.

### Shared Modules You'll Use

| Module | Purpose |
|--------|---------|
| `LiveHelpers.Mount` | Mounting the scheduling LiveView and applying URL parameters (timezone, organiser, customisation, owner preview, calendar subscription) |
| `LiveHelpers.StepEntry` | What entering the schedule, questions and booking steps sets up, and meeting-type assignment |
| `LiveHelpers.Tracking` | First-touch UTM and referrer attribution (`assign_tracking/2`, `tracking_path/2`) |
| `EventHandlers` | Page-level events outside the steps: language switcher, timezone search |
| `Journey` | The theme's journey: moments collecting facts, the navigator showing them, the outcomes. `classic/1` expands `steps:`, `build!/2` checks a journey while the theme compiles, `facts/0` is the fact registry (plus `config :tymeslot, :extra_booking_facts`) |
| `Journey.Runtime` | The booking engine: routes every step event (`handle_step_event/4`), shows a moment or an outcome (`transition_to/3`), starts again from the confirmation (`restart/1`), takes the step indicator's click (`navigate_to_step/2`) |
| `Journey.Facts.*` | The four facts, `MeetingType`, `Slot`, `Answers` and `Attendee`: each owns its events, what showing a moment that collects it sets up (`enter/2`), and whether the booker may move on (`continue/1`); `Journey.Ambient` holds the timezone picker's events, which belong to none |
| `Journey.Navigators.Paged` | The classic navigator: one moment per screen, Next and Back, the step indicator's numbers |
| `InfoHandlers` | The LiveView's mailbox: `route/2` dispatches availability results, slot loading, calendar refreshes and payment broadcasts |
| `StepEvents` | `update/2` and `handle_event/3` every step component delegates to; defines the canonical event names a step template may use |
| `SchedulingInit` | Socket state initialization — `assign_theme_state/1` for full scheduling state (prefer this), `assign_base_state/1` for core-only assigns |
| `BookingFlow` | Form validation and submission |
| `LocalizationHelpers` | Date/time/duration formatting: `format_date/1`, `format_duration/1`, `format_booking_datetime/3`, `format_time_by_locale/1` (respects locale 12h/24h setting — always use this for time slot display), `day_name_short/1` (localized weekday abbreviations), `get_week_display/1` (formatted week range string). `format_advance_booking_days/1` (the booking-window phrase in the schedule header, e.g. "2 weeks in advance"), `weekday_headings/1` (translated three-character weekday headings starting on the given week start, matching the month grid). Meeting types arrive pre-ordered by the user's configured `sort_order` — never re-sort them in theme components. |
| `BookingText` | The overview step's introductory copy, and `duration_label/1`: the meeting length a step shows, taken from the step's assigns whole: the chosen date's own on a fixed-date group type (or the range of the dates still to choose from), else the length being booked, else the selected duration. Use it, and `length_badge/1` on a confirmation, rather than reading the meeting type's duration in a template. `price_label(meeting_type, @host_currency, @locale)` is a paid meeting type's price in the organiser's currency, written the way the guest's locale writes amounts, `nil` for a free one. `Components.MeetingPrice.hint/1` draws it as a pill beside a paid type, rendering nothing for a free one. |
| `ConfirmationText` | What the confirmation step announces: `status/1` (`:held`, `:rescheduled` or `:confirmed`; a held booking wins over a reschedule), `held_message/2` and `organizer_fragment/1`. The theme keeps its own headline per status. |
| `Tymeslot.Timezones` | Human-readable timezone display: `Timezones.format/1` — use this in confirmation and booking components instead of string-splitting the IANA timezone identifier |
| `TymeslotWeb.Live.Scheduling.CalendarHelpers` | Calendar/week day generation (`get_week_days/4` — pass `@user_timezone`), `anchor_on_opening_day/1` (opens the calendar on the first day the minimum notice leaves open, today when there is none, in the visitor's timezone; never compute "today" in a theme), `anchor_on/2` (positions the month and week on a date, the week starting on `:week_start`), `anchor_on_selection/1` (the schedule-step opening: a bookable chosen or linked day, else the opening day), `untouched?/1` (whether the calendar is still where the page left it), week and month navigation (`handle_week_navigation/2`, `handle_month_navigation/2`; both are shared schedule events, so a theme only renders buttons sending `prev_week`/`next_week` or `prev_month`/`next_month`), availability fetching, slot parsing. Visible date boundaries come from `Tymeslot.Availability.Calculate.display_range/3`, which takes the `:week_start` assign. **Note:** this lives under `live/scheduling/`, not `themes/shared/`. |
| `TymeslotWeb.Live.Scheduling.CalendarNavigation` | Navigation boundary checks: `prev_month_disabled?/3`, `next_month_disabled?/4` (pass `@organizer_profile.advance_booking_days`), `prev_week_disabled?/2`, `next_week_disabled?/3` (pass `advance_booking_days`); wire these to nav button `disabled` attributes. `month_nav_label/1` (`:prev` or `:next`) is the translated accessible name of a month calendar's previous or next button that shows only a glyph. Also under `live/scheduling/`. |
| `PathHandlers` | Navigation with locale preservation; `organizer_scheduling_path/1` for back-to-calendar links in cancel/reschedule pages; `calendar_ics_path/1` and `google_calendar_path/1` for the confirmation step's add-to-calendar links (`nil` until the meeting exists, and for a series, which is what hides each link; bind each once in the component's `render/1`) |
| `Customization.Helpers` | `assign_theme_customization/3` (assigns `:theme_tokens`, done for you on mount) and `prepare_wrapper_assigns/1`, which derives `@background` (the background descriptor, `@theme_tokens.media[:background]`), `@has_video_background` and `@show_language_switcher` |
| `ThemeStyle` | `theme_style/1` writes the tokens' `<style>` block (the shell calls it); `inline_background/1` turns a gradient, colour or image descriptor into the inline style for your background element |
| `LocaleHandler` | Applies a locale switch to the socket — `handle_locale_change/2`. The language switcher's locale list comes from `Tymeslot.Locales.supported/0` (each entry a `%{code:, name:, country_code:}` map) |
| `SchedulingLive` | Shared LiveView macro: `use TymeslotWeb.Themes.Shared.SchedulingLive, wrapper: &Wrapper.x/1, steps: %{…}` (the classic journey) or `journey: [...]` generates every callback and `render/1`; a theme's `live.ex` is only this `use` |
| `SchedulingPage` | The generated `render/1`: the wrapper around the moments the navigator shows, or the outcome's component; the readiness/error message, the awaiting-payment screen, the first moment for an unknown state |
| `VideoSources` | `<.video_sources sources={@background.sources} />` inside your `<video>` |
| `Shared.Components.MeetingDetails` | Shared `meeting_detail_rows/1` component for cancel/reschedule pages; renders date, time, timezone, and organizer rows with icons |
| `Shared.Components.AwaitingPayment` | Shared `awaiting_payment/1` component for the transitional `:awaiting_payment` state in paid embedded bookings — `<AwaitingPayment.awaiting_payment checkout_url={@awaiting_payment_checkout_url} />` |
| `Shared.CustomQuestions.{Engine, Events, Inputs.Renderer}` | Shared engine, event delegation, and input renderers for the custom-questions step. Your theme's `CustomQuestionsComponent` provides the chrome and delegates `handle_event` to `Events`; `Inputs.Renderer` renders each field type. Its navigation events are the canonical `next_step` and `back_step`, as on every other step. |

## Quick Start

### 1. Create Theme Directory Structure

Create the following directory structure for your new theme:

```
lib/tymeslot_web/themes/aurora/
├── scheduling/
│   ├── components/
│   │   ├── booking_component.ex
│   │   ├── confirmation_component.ex
│   │   ├── custom_questions_component.ex
│   │   ├── overview_component.ex
│   │   └── schedule_component.ex
│   ├── live.ex                 # No state_machine.ex: the journey engine is shared
│   └── wrapper.ex              # Background and wrapper classes around ThemeShell
├── meeting/
│   ├── cancel.ex
│   ├── cancel_confirmed.ex
│   └── reschedule.ex
├── poll/
│   └── voting.ex
├── payment/
│   ├── cancelled.ex
│   └── processing.ex
└── theme.ex

assets/css/scheduling/themes/aurora/
├── modules/
│   ├── variables.css           # Design tokens (colors, spacing, typography)
│   ├── base.css                # Root layout, theme wrapper
│   ├── iframe.css              # Theme-specific embed rules (required)
│   ├── typography.css          # Text styles with fluid clamp() sizes
│   ├── video.css               # Video background (if supported)
│   ├── overview.css            # Organizer profile (optional)
│   ├── calendar.css            # Calendar grid + container queries
│   ├── time-slots.css          # Time slot grid + container queries
│   ├── schedule-header.css     # Schedule header + timezone selector
│   ├── booking-form.css        # Booking form + container queries
│   ├── custom-questions.css    # the theme's own part of the questions step (optional)
│   ├── confirmation.css        # Confirmation step
│   ├── components.css          # Buttons, inputs, duration cards (or split further)
│   └── language-switcher.css   # Language dropdown
└── theme.css
```

**Tip**: Start from the persona sheet ([Start from a story](#start-from-a-story)); once its axes pass the rubric, copy the shipped theme closest to the journey it chose and modify it.

### 2. Register Your Theme

Theme registration is split across **two** modules so the dependency only ever
flows web → domain:

**a. Theme facts** — add an entry to the map `shipped_themes/0` returns in
`lib/tymeslot/themes/catalog.ex` (pure domain data: no module, CSS,
or image references):

```elixir
aurora: %{
  id: "3",
  key: :aurora,
  name: "Aurora",
  heading_style: :generic, # or :named, to open with "Schedule with <organiser>"
  customization_spec: Tymeslot.ThemeCustomizations.AuroraSpec,
  status: :active
}
```

Start a new theme at `status: :beta`: it is hidden from the theme pickers but
reachable with `?theme=<id>`. Switch it to `:active` when it is ready to offer.

The description shown in the dashboard is the theme's own, translated, not a
catalogue fact.

**b. Presentation bindings** — none to write: no registry edit is needed. The theme
module must be named after the Catalog key, `TymeslotWeb.Themes.<Key>.Theme`
(`TymeslotWeb.Themes.Aurora.Theme` for `:aurora`), in
`lib/tymeslot_web/themes/<key>/theme.ex`. `Registry` derives the module from the
key while it compiles (`Registry.Definitions.conventional_module/1`) and joins it
to the facts into the `theme_definition` the web layer consumes, without naming
the module, so editing a theme recompiles nothing else. A theme whose module does
not follow the convention fails `registry_test.exs`, naming the key. Nothing else is bound: the stylesheet
path (`/assets/scheduling-theme-aurora.css`) and the `aurora-theme` class derive
from the key, and the picker's preview image and description come from the theme
module's `metadata/0`. So the theme's CSS directory must be named after its
key: its build configuration (a Tailwind profile writing
`../priv/static/assets/scheduling-theme-aurora.css`, a dev watcher and the
`assets.build`/`assets.minify` entries) is derived from the directories under
`assets/css/scheduling/themes/` through `config/theme_stylesheets.exs`, and
`ThemeStylesheetsTest` fails until every shipped theme has a directory and every
directory is a shipped theme's key. Domain code (profiles, theme customisations)
reads facts from `Catalog` directly and never reaches into the web layer.

### 3. Implement Required Functions

Your theme module is one `use`:

```elixir
defmodule TymeslotWeb.Themes.Aurora.Theme do
  @moduledoc """
  Aurora: northern lights design with a 4-step booking flow.
  """

  use TymeslotWeb.Themes.Core.Theme,
    live_view: TymeslotWeb.Themes.Aurora.Scheduling.Live,
    preview_image: "/images/ui/theme-previews/aurora-theme-preview.webp",
    description:
      dgettext_noop("dashboard_appearance", "Northern lights design with a 4-step booking flow."),
    story:
      dgettext_noop(
        "dashboard_appearance",
        "My visitors should see the northern lights before they see a calendar."
      ),
    axes: [
      flow: :paged_wizard,
      entry: :meeting_type_first,
      spatial: :split_screen,
      time_view: :month_grid,
      conversion: :atmosphere,
      voice: :warm,
      surface: :flat_bold
    ]
end
```

The example shows the classic journey (`flow: :paged_wizard`, a `steps:` theme) for brevity. A new theme takes its journey from its persona sheet: see [Journeys: facts, moments and navigators](#2-journeys-facts-moments-and-navigators), and the journey fixtures (`test/support/journey_fixtures/`) for worked examples of a continuous, a transcript and a time-first journey.

`use TymeslotWeb.Themes.Core.Theme` declares `TymeslotWeb.Themes.Core.Behaviour` and generates every callback. The render callbacks dispatch by convention to `render/1` in modules under your theme's namespace: `Meeting.Reschedule`, `Meeting.Cancel`, `Meeting.CancelConfirmed`, `Poll.Voting`, `Payment.Processing` and `Payment.Cancelled`. A missing one is a compile warning, which the build treats as an error. Or name a shell: `use TymeslotWeb.Themes.Core.Theme, ..., page_shell: &MyTheme.Pages.page_shell/1` gives the theme all six pages from `Shared.DefaultPages`, each shared body inside that function component, which receives `page`, `theme_tokens`, `organizer_profile`, `locale` and `language_dropdown_open` (`theme_tokens` and `organizer_profile` are `nil` on a payment page's dead render) and draws the theme's wrapper and a `booker-card` card. Import `shared/components/manage-pages.css` and set the tokens its header lists. Folio's `pages.ex` is the shipped example, the fixture theme's the smallest. Override a callback (with `@impl TymeslotWeb.Themes.Core.Behaviour`) only if your theme needs a different mapping. An override replaces every clause of that callback, so one that handles only some pages or actions must call `super/2` for the rest. The description must be a `dgettext_noop/2` call; `metadata/0` translates it at call time.

#### Story, axes and voice

A theme is a persona before it is a look. `story:` is the persona's one-sentence line in the organiser's own words, a `dgettext_noop/2` call in the description's domain (`story/0` translates it). `axes:` places the theme on the seven design axes of `TymeslotWeb.Themes.Core.Axes` (`flow`, `entry`, `spatial`, `time_view`, `conversion`, `voice`, `surface`), one value each from `Axes.values/1`. Both are required: the macro refuses a theme without them, a story in another domain than the description, an axis missing, unknown or repeated, or a value outside its axis, naming the problem. `ThemeInfo.get_theme/1` carries both.

`theme_rubric_test.exs` compares every pair of shipped themes (`ThemeTestMatrix.ids/0`) and fails when two differ on fewer than three axes: two such themes tell the same story whatever their colours, so change the newer theme's persona, not the rubric. The one exemption is Quill and Rhythm, named in the test with its reason; the commit that gives Rhythm its own voice removes it, and a second test fails for an exemption whose pair no longer needs it.

`voice:` (optional) names a module implementing `TymeslotWeb.Themes.Shared.Voice`, which words the booking lines every theme shares: the overview heading, greeting and instruction (`BookingText`), the held-request sentence and the "with <organiser>" fragment (`ConfirmationText`), the submit button (`BookingLabels`), and the notice for a time someone else booked meanwhile (`BookingErrorMessage.voiced/2`). The shared modules decide which line applies and ask the voice first, keeping the shared wording for a line the voice leaves alone (`text/2` returns `nil`). The keys are a closed set (`Voice.keys/0`, each with its bindings in `Voice`'s moduledoc); asking for any other raises. Each line is a literal `dpgettext("booking_voice", "<theme key>", "...")`, so extraction puts every voice in the one `booking_voice` domain, one context per theme. Your step components pass your theme's key to those modules (`BookingText.greeting(@organizer_profile, name, :aurora)`), so the voice reaches them; the organiser's own wording still wins over any voice. The fixture theme's `voice.ex` (`test/support/fixture_theme/`) is the smallest example; it lives in the test build, which extraction never compiles; Paper's `voice.ex` is the shipped example. A theme's own lines, the ones only its moments say, go in the same domain under the same context (`dpgettext("booking_voice", "paper", ...)`), so one theme's voice is one context and `booking`'s budget stays for the shared lines.

### 4. Test It Works

Add the theme to `TymeslotWeb.ThemeTestMatrix`. `test/tymeslot_web/themes/theme_contract_test.exs`
then holds it to the contract (LiveView, picker metadata, meeting, poll and payment
pages), and the shared flow suites run it through a booking:

```bash
mix test test/tymeslot_web/themes/theme_contract_test.exs
# Run the production checklist
mix test test/tymeslot_web/live/themes/theme_production_checklist_test.exs
```

The production checklist runs every shipped theme (`ThemeTestMatrix.ids()`; the test-only themes are covered by the registered suites) and checks:
- All meeting types are displayed
- Theme handles edge cases (no meeting types, long names)
- Basic mobile readiness

## CSS Architecture

### Modular Structure

Themes use a **modular CSS architecture** located in `assets/css/scheduling/`:

```
assets/css/scheduling/
├── shared/                        # Shared by every theme
│   ├── entry.css                 # Imported first by every theme.css: Tailwind, primitives, variants, @source
│   ├── tokens.css                # The token contract and the derived tokens
│   ├── reset.css                 # CSS reset
│   ├── fonts.css                 # Self-hosted @font-face rules and the --font-stack-<id> / --font-heading-<id> stacks
│   ├── layout.css                # Fallback radius scale, reCAPTCHA badge, honeypot field, status screens
│   ├── utilities.css             # Loading-spinner animation, hour-picker count badge
│   ├── brand-tokens.css          # Tailwind @theme block for the reCAPTCHA notice
│   ├── background-motion.css     # Background video pause/play toggle
│   ├── embed.css                 # Embed shell rules (booker hook classes)
│   └── components/               # Shared component styles (structure and states; themes set tokens)
│       ├── approval-notice.css
│       ├── booking-fields.css    # Guest and location fields
│       ├── custom-questions.css  # The questions step's yes/no tiles and option cards
│       ├── flash.css             # Core's flash toast, restyled from the theme's tokens
│       ├── language-switcher.css
│       ├── manage-pages.css      # Default meeting pages, for a theme with a page_shell
│       ├── payment-pages.css
│       ├── polls.css
│       ├── preview-notice.css
│       ├── slot-list.css
│       ├── timezone-picker.css
│       └── week-grid.css         # WeekGrid, for a theme with a week view
└── themes/
    ├── quill/                         # Quill theme (glassmorphism) — fine-grained split
    │   ├── modules/
    │   │   ├── variables.css         # Design tokens
    │   │   ├── base.css              # Root layout, theme wrapper
    │   │   ├── iframe.css            # Theme-specific embed rules
    │   │   ├── video.css             # Video background
    │   │   ├── typography.css        # Text styles
    │   │   ├── animations.css        # Keyframes / transitions
    │   │   ├── glass-card.css        # Glassmorphism container (container query context)
    │   │   ├── buttons.css           # Buttons
    │   │   ├── spinner.css           # Loading spinner
    │   │   ├── meeting-details.css   # Meeting detail rows
    │   │   ├── text-utilities.css    # Text helpers
    │   │   ├── steps.css             # Step indicator
    │   │   ├── schedule-header.css   # Schedule header
    │   │   ├── timezone.css          # Timezone selector
    │   │   ├── calendar.css          # Calendar + container queries
    │   │   ├── time-slots.css        # Time slots + container queries
    │   │   ├── booking-form.css      # Booking form
    │   │   ├── custom-questions.css  # Its own part of the questions step
    │   │   ├── overview.css          # Organizer profile
    │   │   ├── confirmation.css      # Confirmation step
    │   │   ├── meeting-pages.css     # Cancel and reschedule pages
    │   │   └── language-switcher.css # Language dropdown
    │   └── theme.css                 # Entry point
    └── rhythm/                        # Rhythm theme (video backgrounds) — coarser split
        ├── modules/
        │   ├── variables.css
        │   ├── base.css              # Root layout + container query context (.scheduling-box)
        │   ├── typography.css
        │   ├── video.css
        │   ├── overview.css
        │   ├── schedule-header.css
        │   ├── booking-form.css
        │   ├── custom-questions.css
        │   ├── confirmation.css
        │   ├── components.css        # All UI controls in one file
        │   ├── language-switcher.css
        │   ├── calendar.css
        │   ├── time-slots.css
        │   └── iframe.css
        └── theme.css
```

Quill and Rhythm deliberately split their modules at **different granularities**:
there is no fixed module list. Quill breaks UI controls into many small files;
Rhythm consolidates them into `components.css`. Match whichever style suits your
theme; only `variables.css`, `base.css`, and `iframe.css` are universally expected.

Each file under `shared/components/` carries a shared component's structure and states, and lists in its header the tokens a theme sets for its look, in its `variables.css` (`custom-questions.css`'s `--option-*` tokens are all optional). Where the themes differ by a whole treatment rather than a value, the declarations stay in the theme's own module under the same selector. `layout.css`'s radius scale (`--radius-sm` to `--radius-full`) is a fallback a theme may override.

### Theme CSS Structure

Each theme's `theme.css` imports the shared entry, then the shared token file right after its own `variables.css`, then its modules:

```css
@import "../../shared/entry.css";        /* Tailwind, shared primitives, variants, @source */

@import "./modules/variables.css";       /* the theme's tokens (MUST come first) */
@import "../../shared/tokens.css";       /* derived tokens (see Token contract) */
@import "./modules/base.css";
@import "../../shared/embed.css";        /* shared embed rules on the booker hook classes */
@import "./modules/iframe.css";          /* the theme's own embed rules */
/* …the theme's own modules, and the shared/components/*.css it uses (every REQUIRED_SHARED_IMPORTS file among them) */
```

### Token contract

`scheduling/shared/tokens.css` is the contract every theme builds on. Its header lists the five kinds of token (inputs, roles, shared-component tokens, derived tokens, defaults). A theme's `variables.css` sets the inputs and defines every role and shared-component token; the derived tokens (`--theme-primary-focus`, `--theme-primary-tint`, `--theme-primary-glow`, `--focus-ring`, `--shadow-{primary,success,danger,warning,info}-*`) are computed with `color-mix()` from the inputs, so a custom palette reaches them automatically. Inputs are only ever overridden on `:root`, never on a wrapper element, or the derived tokens stop following them.

`mix css.check_tokens` fails when a theme's `variables.css` lacks one of the tokens in its required list (the `--space-*` scale, the inputs, the roles, the `--status-*` tokens, the per-component tokens each shared file lists in its header, and the scale tokens below). The shared files read these scale tokens from the theme, so a theme that left one out would silently drop every declaration reading it:

- Borders: `--border-subtle`, `--border-light`, `--border-medium` (timezone picker, booking fields)
- Surfaces: `--surface-subtle`, `--surface-light`, `--surface-medium`, `--surface-intense` (timezone picker, booking fields)
- Error tint: `--theme-error-light` (booking fields)
- Type: `--theme-font-family` (a `var(--font-stack-<id>)`, see *Fonts* below), `--theme-font-size-3xs`, `-2xs`, `-xs`, `-sm`, `-base`, `-md`, `-lg`, `-2xl`, `-3xl`; `--letter-spacing-wide`
- Sizes and effects: `--space-hairline`, `--icon-sm`, `--shadow-md`

`shared/tokens.css` defaults 27 tokens on `:where(:root)`, so a theme defines them only to change them: the border widths, font weights, line heights and transitions, `--z-dropdown`, `--flag-height`, `--dropdown-max-height`, `--readiness-card-max-width`, the role aliases `--line-1`, `--line-2`, `--surface-1` and `--notice-warning`, the solid pairs `--theme-primary-solid(-hover)` and `--theme-accent-solid`, the polls' "yes" colour `--poll-yes-ink` (`--theme-accent`), the `--chrome-*` tokens over a background photo or video, and `--print-line`. A theme's `:root` outranks them whatever the import order.

The radius scale they read (`--radius-sm`, `-md`, `-lg`, `-xl`, `-2xl`, `-full`) has fallback values in `shared/layout.css`, so a theme defines those only to change them.

`--density` is the one role `shared/tokens.css` defines itself, as `1` on `:root`. A theme's spacing may multiply by it (`calc(var(--space-md) * var(--density))`); a theme that declares the density option gets its value from the server's block, which outranks `:root`, and a theme without it leaves it at `1`.

The required list cannot fall behind the shared styles: the check also collects every `var()` that `shared/**/*.css` reads without a fallback, and fails, naming the token, when one is neither defined in a shared file nor on the list. A new token read in a shared file is therefore added to `REQUIRED_TOKENS` in `scripts/test_css_tokens.sh`, to every theme's `variables.css`, and to this list.

### Fonts

`scheduling/shared/fonts.css`, imported by `shared/entry.css`, declares the self-hosted fonts (files under `priv/static/fonts/`, whose `README.md` records their source, version and checksums) and, on `:root`, one body stack and one heading stack per font id: `--font-stack-<id>` and `--font-heading-<id>` for `system`, `inter`, `plex`, `classic`, `literary`, `editorial` and `quiet`. A theme sets `--theme-font-family` in its `variables.css` to one of the body stacks (`--theme-font-family: var(--font-stack-inter);`) and, where its headings differ, `--theme-font-heading` to a heading stack; `--theme-font-heading` defaults to the body family (`shared/tokens.css`). Never name a font family in a theme: a family nothing declares is silently replaced by the system font. Quill and Rhythm use `var(--font-stack-inter)`; `SharedFontsTest` fails for a shipped theme whose `--theme-font-family` is not one of the shared stacks. A face is only downloaded when something renders in it, so the unused ones cost nothing.

### Intrinsic Responsiveness

Themes use **CSS container queries** and **fluid sizing** instead of viewport breakpoints. Each component file owns its base styles, container queries and component-level iframe overrides in one place; the shared embed shell is in `shared/embed.css`.

**Container query context:** The primary content container (`.scheduling-box` for Rhythm, `.glass-morphism-card` for Quill, `.paper-card` for Paper) has `container-type: inline-size; container-name: scheduling;`. All child components can use `@container scheduling (...)` queries.

**Fluid sizing with `clamp()` and `cqi` units:**
```css
.slide { padding: clamp(0.75rem, 3cqi, 1.5rem); }
.calendar-day { padding: clamp(0.25rem, 1cqi, 0.75rem); }
```

The `cqi` unit resolves against the nearest ancestor with `container-type: inline-size`.

**Fluid grids with `auto-fit`:**
```css
.slot-list__grid { grid-template-columns: repeat(auto-fit, minmax(5rem, 1fr)); }
```

**Container queries for discrete layout switches:**
```css
@container scheduling (min-width: 480px) {
  .calendar-monthly { display: grid; }
  .calendar-weekly { display: none; }
}
```

**What stays as `@media`:**
- Height-based switches (`@media (max-height: ...)`) — container height queries have limited support. Such a switch is for a page opened on its own: nest its rules in `:where(html:not([data-embedded]))`, so it never applies in an embed, whose height follows its content (`mix css.check_tokens` checks it; see `shared/embed.css`)
- `prefers-reduced-motion` and `print`, co-located in the component they affect
- Elements outside the container query context (e.g. language switcher, which sits outside the primary content container) — these must use viewport `@media` queries since `@container` only matches descendants of the container element

**Browser support:** Safari 16+, Chrome 105+, Firefox 110+.

### Template Guidelines

Templates define structure, CSS defines appearance:
- Use semantic CSS class names describing what the element IS (`.calendar-grid`, `.duration-card`)
- No visual classes in templates (no `rounded-xl`, `shadow-lg`)
- No layout classes in templates (no `flex-row`, `grid-cols-2`)
- No responsive classes in templates (no `sm:`, `md:`, `lg:`)
- Each theme owns its step templates. The shared components listed below have fixed markup: a theme styles their classes in its own CSS and never restructures them.

### Shared Components

The **step layouts** are theme-owned: duration cards, calendar day buttons and the booking step's card are rendered and styled by each theme. Pieces whose behaviour (accessibility, grouping, events, wording, anti-spam) must not drift between themes are shared components with fixed markup and block-element class names; each theme styles those classes in its own CSS.

Shared across themes:

- **`Shared.Components.CustomAnswers`** (`custom_answers/1`): the confirmation step's "Your answers" list. Classes `custom-answers`, `custom-answers__heading`, `__list`, `__row`, `__label`, `__value`.
- **`Shared.Components.ProfileIntro`** (`headline/1`, `bio/1`): the organiser's headline and bio (`Profiles.update_intro/2`). Pass `profile={@organizer_profile}`; each renders nothing when its field is empty. The headline is `p.profile-intro__headline`; the bio is `div.profile-intro__bio` holding one `p.profile-intro__paragraph` per blank-line-separated block, the organiser's single line breaks as `<br>`, everything escaped. Tests select them by `data-testid="profile-headline"` and `"profile-bio"`. Folio's overview shows them (`themes/folio/components/masthead.ex`); Quill and Rhythm do not.
- **`Shared.Components.SlotList`** (`slot_list/1`): the schedule step's time-slot panel, with the heading, the screen-reader status line, flat and by-hour grouping, the slot buttons, and the prompt, loading, error and fully-booked states. Classes `slot-list`, `slot-list__heading`, `__body`, `__groups`, `__period`, `__period-label`, `__grid` (`--minutes`), `__slot` (`--selected`, `--hour`, `--expanded`), `__hour-label`, `__hour-count`, `__prompt`, `__loading`, `__error`, `__empty`. Pass `heading_tag`/`period_tag` to fit your page's heading outline, and the `:loading`, `:error` and `:empty` slots only if your theme renders those states with its own markup. Tests select slots by `data-testid="time-slot"` and `"slot-hour"`, never by class.
- **`Shared.Components.WeekGrid`** (`week_grid/1`): a week of free times on one screen, for a theme with a week view: one column per day from `week_start` (the first day of the week on screen, on the visitor's `:week_start`), each listing its times, with previous and next week controls; one click on a time picks the day and the time together (`select_slot`). Classes `week-grid` (`--loading`), `week-grid__nav`, `__nav-button` (`--prev`, `--next`), `__nav-icon`, `__range`, `__days`, `__day` (`--today`), `__day-heading`, `__day-name`, `__day-date`, `__slots`, `__slot` (`--selected`), `__empty`, `__loading`, `__error`, `__jump`; the shared structure is `scheduling/shared/components/week-grid.css` (import it after `shared/tokens.css`; it reads the contract tokens plus `--week-grid-gap`), and the grid is its own container (`week-grid`), showing seven days, then three, then one as it narrows. Pass the flow's week assigns (`week_slots={@week_slots}`, `loading={@week_slots_loading}`, `error={@week_slots_error}`) and `week_start={@current_week_start}`, `selected_date`, `selected_time`, `today={@calendar_today}`, `user_timezone`, `booking_window_days`, `landing_week={CalendarHelpers.landing_week(assigns)}` (the grid then offers a jump back to the week the page landed the booker on), `target={@myself}`, and `heading_tag` to fit your outline. The grid asks for its week itself: while `week_slots` is nil it pushes `load_week` on appearing and on every join. Markup of the theme's own between the week navigation and the days (a day picker for narrow screens, a notice) goes in the `:before_days` slot, which renders inside the grid in every state, so it answers to the grid's own container queries. Tests select times by `data-testid="week-slot"` with `data-date` and `data-time`. Pass `meeting_type` and a group type's times show their spots, as `SlotList`'s do (`week-grid__slot--seats`, the shared `SeatBadge`). Paper renders it on its schedule step when its `calendar_view` option is `week` (`Options.CalendarView`, read as `@theme_tokens.media[:calendar_view]`), and its month calendar otherwise.
- **`Shared.Components.TimezonePicker`** (`timezone_picker/1`): the timezone dropdown, search box and options. Classes `tz-picker`, `tz-picker__trigger`, `__panel`, `__search-wrapper`, `__search`, `__options` (which also carries your theme's `scroll-y`), `__option`, `__option-content`, `__option-flag`, `__option-text`, `__option-label`, `__option-offset`. The trigger's visible content is your `:trigger` slot; the screen-reader "Your timezone:" prefix is added for you. Render flags with `FlagHelpers.timezone_flag/1`.
- **`Shared.Components.BookingForm`** (`booking_form/1`): the booking step's form (name, email, message, `id="booking-form"`, `data-testid="booking-form"`) with the honeypot, the bot check's form attributes (whichever provider runs: `SecurityFields.captcha_form_attrs/3` spread on the form), the per-field errors and blur validation (see [BookingFlow](#bookingflow)) and, after its inner block (put the guest field there), `SecurityFields.captcha_notice/1` (Google's notice under reCAPTCHA, nothing for ALTCHA). The bot check's field itself (reCAPTCHA's hidden token or the ALTCHA widget) is `BookingForm.bot_check/1`, which the theme renders directly above its action row (Back and Book), outside the form; it names the form with `form="booking-form"`, as the submit button does, and `theme_bot_protection_test.exs` holds every registered theme to that placement. A theme never writes bot-check markup of its own: hand-written reCAPTCHA markup breaks under ALTCHA. The ALTCHA widget takes the theme's roles (`--surface-1`, `--ink-1/2`, `--line-2`, `--theme-primary`, `--theme-success`, `--theme-danger`, `--radius-control`) through `.altcha-field` in `shared/components/booking-fields.css`; a theme's `booking-form.css` may set the widget's `--altcha-*` properties on `.altcha-field` too. Pass `form={@form}`, `validation_errors={@validation_errors}` and `target={@myself}`; a theme sets `class`, `contact_class` (a wrapper around name and email), `message_rows` and `labels`, never the structure. `theme_booking_step_parity_test.exs` fails for a shipped theme whose booking step lacks the anti-spam fields.
- **`Shared.Components.MeetingPageBodies`** (`cancel/1`, `reschedule/1`, `cancel_confirmed/1`) and **`Shared.DefaultPages`**: theme-neutral meeting page bodies (classes `manage-page`, `manage-page__*`, styled by `scheduling/shared/components/manage-pages.css` through contract tokens) and the six pages a theme with a `page_shell:` gets, each body inside the shell in `<div class="manage-page manage-page--<page>" data-testid="<theme key>-<page>">`: the payment pages too, under the meeting pages' status icon (`MeetingPageBodies.status_icon/1`), centred heading and language switcher, with their date and time in a `payment-page-date` span kept on one line.
- **`Shared.Components.ThemeShell`**: what every booking page must carry, whatever its layout, as three function components your wrapper renders once each. `theme_shell/1` is your outermost element (`class`, `locale`, `theme_tokens`), marked `data-booker-root` for the shared embed rules, holding the customisation `<style>` block, your background (`:background` slot) and then your own markup. `chrome/1` (`language_class`, `locale`, `language_dropdown_open`, `show_language_switcher`, `owner_preview`) is the owner-preview notice and the language switcher, at the top of your content. `extensions/1` (`theme_id`, `organizer_user_id`, `should_show_branding`, and `demo_mode` spread with `{Map.take(assigns, [:demo_mode])}`) is the configured theme extensions, after your content. Between them the layout is yours: Quill and Rhythm keep a page grid (`.booker-page`) with a content area and the extensions as its footer row; the fixture puts all three straight inside the root. After the extensions, and outside any guard on them (the payment pages pass `show_extensions={false}` but keep it), your wrapper also renders the organiser's legal links once: `<Shared.Components.LegalLinks.footer links={@legal_links} />`, from a required `attr :legal_links, :map` every page passes (`Profiles.public_legal_links/1`, assigned with `:organizer_profile`). It renders nothing when neither link is set. Put it inside your page grid, as its last row, not after the grid: a grid sized to the viewport would push it below the fold and off the grid's background. It is styled once for every theme (`scheduling/shared/components/legal-links.css`, which your `theme.css` imports) through the contract roles. `style_attrs/1` spreads an optional inline style onto an element of your own (no attribute at all for `nil`). `booker_hook_classes_test.exs` holds every registered theme's booking page to the obligations.
- **`Shared.Components.SessionList`** (`session_list/1`): the schedule step's list of a fixed-date meeting type's planned sessions, each with its start and end, its seats and when registration closes; an open one sends `select_date` for its day, a full or closed one is listed but disabled, and with nothing left to choose a notice says why (ended, fully booked, registration closed, or nothing planned). A type whose dates are booked together, a package, shows them all as one list to read instead, with its seats and price and, when it cannot be booked, why. Pass `sessions={assigns[:planned_sessions]}`, `meeting_type`, `currency={assigns[:host_currency]}`, `locale={assigns[:locale]}`, `selected_date`, `timezone={@user_timezone}` and `target={@myself}`; it renders nothing for any other type, and `SessionList.show_calendar?/1` says whether to render the calendar beside it. Classes `session-list`, `session-list-title`, `session-list-notice`, `session-list-items`, `session-list-item` (`is-selected`), `session-list-when`, `session-list-status`, styled by `scheduling/shared/components/group-session.css`; a package's list is `package-dates`, in `scheduling/shared/components/series.css`. Tests select it by `data-testid="session-list"` and `"session-entry"`, a package by `"package"` and `"package-date"`.
- **Data utilities** (`TymeslotWeb.Components.MeetingUtils`): `normalize_slot_list/1`
  and `normalize_slot_time/1` normalise time-slot data.
- **`Shared.Components.MeetingDetails`** (`meeting_detail_rows/1`) — the date/time/
  timezone/organizer row layout used by the cancel and reschedule pages.
- **`Shared.Components.AwaitingPayment`** (`awaiting_payment/1`) — the
  `:awaiting_payment` state placeholder for paid embedded bookings.
- **`Shared.VideoSources`** (`video_sources/1`) — `<source>` elements for video
  backgrounds, used inside each wrapper's `<video>` element.
- **`Shared.CustomQuestions.Inputs.Renderer`** plus the per-type input components: the custom-questions field renderers, styled by `scheduling/shared/components/custom-questions.css` (the yes/no tiles and option cards). The theme's `CustomQuestionsComponent` supplies the chrome (card, progress indicator) and delegates rendering and events to the shared engine. The step's events are `answer`, `multi_toggle`, `next_step` and `back_step` (the canonical navigation names every step uses), plus the theme's own `theme:<name>` events, relayed untouched; a step event nothing handles is dropped with a warning (see [Event Communication Pattern](#6-event-communication-pattern)).
- **`TymeslotWeb.Components.LanguageSwitcher`** (`language_switcher/1`) — the locale
  dropdown, rendered by `ThemeShell.chrome/1`.

### Blocks

Blocks are function components for a fact, under `TymeslotWeb.Themes.Shared.Blocks`, rendering the markup contract and styled only through tokens. Each has its CSS in `assets/css/scheduling/shared/blocks/<name>.css`, which no shipped theme imports: a theme rendering a block imports its file after `shared/tokens.css`. `mix css.check_tokens` holds `shared/blocks/` to the same spacing, border-width and token rules as `shared/components/`. A theme may write its own markup for any fact instead.

None of them takes a `today` attribute. A block that says "Today" computes it from the visitor's `user_timezone` (`CalendarHelpers.visitor_today/1`, read through `Tymeslot.Clock`), not from the `calendar_today` the page recorded earlier, which a change of timezone or midnight leaves stale.

| Block | For | What it renders and sends |
|---|---|---|
| `MonthCalendar.month_calendar/1` | slot (date) | Quill's month grid without its look: the month between previous and next controls (`prev_month`, `next_month`, `data-intent="earlier"` and `"later"`, disabled where `CalendarNavigation` says the booking window ends), weekday headers starting on `first_day` (pass `first_day={@week_start}`; the days are laid out on it too), one `data-fact="date"` button per day (`data-value` the ISO date, `select_date`, `data-testid="calendar-day"`), disabled unless free, while a padded day of a neighbouring month carries no `data-fact`; today `aria-current`, the chosen day `aria-pressed`; pass `error={@month_availability_error}` for the notice of a month that failed to load. Classes `month-calendar__*`; tokens `--month-calendar-gap`, `--month-calendar-day-size` |
| `DayChips.day_chips/1` | slot (date) | the first `count` free days from today, from the month's availability map (`availability`, `availability_status`, `user_timezone`, `error={@month_availability_error}`), labelled "Today", "Tomorrow", "Thu 9" (`DayChips.day_label/2`), each a `data-fact="date"` button (`select_date`) in a group labelled "Select a Date"; loading, error and empty states. It renders no `later` control, so it is bounded: a test that needs a far date uses the month calendar. Classes `day-chips__*`; token `--day-chips-gap` |
| `NextSlots.next_slots/1` | slot | the first `days` (default 3) days with free times (in `user_timezone`) as large `data-fact="slot"` buttons (`select_slot`, `data-date`, `data-time`), the rest of the loaded week behind "More times" (client commands, no round trip; `id` scopes them), and "Next week" (`data-intent="later"`, `next_week`) always after the last day shown, so a visitor whose week still has free times can reach the next. Asks for its week (`load_week`) like `WeekGrid`, through `WeekSlots.free_days/2` and `WeekSlots.view_state/3`. Classes `next-slots__*`; token `--next-slots-gap` |
| `AgendaIndex.agenda_index/1` | slot | the week as rows of a date and its times as text buttons (`data-fact="slot"`), with week controls (`prev_week`, `next_week`, `data-intent="earlier"`, `"later"`). Asks for its week, through the same `WeekSlots` functions. Classes `agenda-index__*`; token `--agenda-index-rule` |
| `SummaryBar.summary_bar/1` | none | the meeting type and length (`length_label={BookingText.duration_label(assigns)}`), then the day and time, each a link to the moment that collected it (`#<moment>-step`, found with `Progress.moment_for/2`); a `nav` labelled "Meeting Details", sticky in its scroll container. Classes `summary-bar__*`; token `--summary-bar-surface` |

`WeekGrid`, `SlotList`, `TimezonePicker`, `BookingForm`, `GuestField`, `LocationField` and `ProfileIntro` (above) are used the same way.

So the dividing line is: **per-step visual layout is theme-owned; cross-cutting
chrome and field rendering is shared.**

When renaming a selector onto a shared class, keep its specificity: a compound rule such as `.time-slot.selected` becomes `.slot-list__slot.slot-list__slot--selected`, not the bare modifier, or an existing `:hover` rule starts winning.

Icon class names stored in the database (e.g., `meeting_type.icon`) must be sanitized before use as CSS class names to prevent CSS injection. Only sanitize the hero-icon path — emoji icons rendered as text content are auto-escaped by Phoenix:

```heex
<%= if String.starts_with?(@icon, "hero-") do %>
  <.icon name={sanitize_css_class(@icon)} class="your-icon-class" />
<% else %>
  <div class="emoji-icon">{@icon}</div>
<% end %>

defp sanitize_css_class(class_name) do
  class_name
  |> String.replace(~r/[^a-zA-Z0-9\-_]/, "")
  |> String.slice(0, 100)
end
```

### iframe.css

The shell rules every theme needs live in `scheduling/shared/embed.css`: body `flow-root` and `max-content` sizing, the booker root (`[data-booker-root]`, which `ThemeShell` puts on your outermost element) sized to content, the footer hidden, the slot scroll region (`.booker-scroll`) released, and full width in the column layout (`.booker-card`). Mark your cards and slot region with those two classes. Your theme's `iframe.css` then holds only what is specific to it: any page grid of your own sized to content (Quill's and Rhythm's `.booker-page` rule lives in theirs), hiding or repositioning a background, card corners, the language switcher's embedded position. `iframe_embed.js` measures the page's `<main>`, which holds the root.

Size-driven compaction (compact calendar, smaller badges, form re-layout) is handled by container queries in each component file — the same queries that handle narrow viewports.

### Iframe Auto-Resize

When the scheduling page loads inside an iframe, `iframe_embed.js` continuously measures the page's content height and posts it to the parent on a 50ms loop. The parent iframe element grows AND shrinks to match — so themes should let the body flow to its natural content height in embedded mode (`height: max-content`, no `height: 100%` chains). See `shared/embed.css` for the shared rules and `themes/<theme>/modules/iframe.css` for the per-theme overrides.

The embedder can supply `data-initial-height` (px) on the container as a placeholder height shown before the first measurement lands (600 when it is left out); `data-min-height` is still accepted as a legacy alias. After the first message, the iframe always matches reported content height.

### Creating Theme CSS

1. **Create theme directory**: `assets/css/scheduling/themes/your-theme/`
2. **Create main theme.css** in the order of [Theme CSS Structure](#theme-css-structure): `../../shared/entry.css`, `./modules/variables.css`, `../../shared/tokens.css`, `./modules/base.css`, `../../shared/embed.css`, then your modules and the `shared/components/*.css` files you use. Every file in `REQUIRED_SHARED_IMPORTS` (`scripts/test_css_tokens.sh`: the entry, `tokens.css`, `embed.css` and the component files for the language switcher, preview and approval notices, the flash toast, booking fields, custom questions, polls and payment pages) must be among them; `mix css.check_tokens` fails, naming the file, for one left out, and for a theme with no `modules/variables.css` or no `theme.css`
3. **Create modular CSS files** in a `modules/` subdirectory — each component file is self-contained
4. **Set container query context** on the primary content container (`container-type: inline-size; container-name: scheduling;`)
5. **No external font imports**: point `--theme-font-family` (and `--theme-font-heading`) at a stack from `shared/fonts.css` (see *Fonts*); a new family is added there, self-hosted, never loaded from a font service
6. **Everything through tokens, nothing hard-coded**: colours live only in `variables.css`; every other file reads tokens. Run `mix css.check_tokens` (part of `mix precommit`).

**Note**: Theme CSS is completely separate from global app styles.

## Theme Requirements

### Must Have
- Theme module implementing `TymeslotWeb.Themes.Core.Behaviour`
- LiveView module that renders without crashing (using the `SchedulingLive` macro)
- Wrapper component for theme layout
- CSS file in `assets/css/scheduling/themes/your-theme/theme.css`, importing every file in `REQUIRED_SHARED_IMPORTS` (`scripts/test_css_tokens.sh`), and `modules/variables.css`; `mix css.check_tokens` fails without them
- `modules/iframe.css` with the theme-specific embed rules (the shared shell is `shared/embed.css`), and the `booker-card` and `booker-scroll` hook classes on the cards and slot scroll region (`ThemeShell` marks the outermost element `data-booker-root`)
- Container query context (`container-type: inline-size`) on the primary content container
- The 4 core booking flow states: **overview**, **schedule**, **booking**, **confirmation**
- Handling for the conditional **`:questions`** state (custom-questions step, when the meeting type has custom fields) and the transitional **`:awaiting_payment`** state (paid embedded bookings)
- All 5 step components as LiveComponents (the 4 core steps + `custom_questions_component.ex`)
- The booking step renders `Shared.Components.BookingForm.booking_form/1`, and `BookingForm.bot_check/1` directly above its action row
- Schedule component with its nav buttons wired to `CalendarNavigation` boundary checks: a weekly strip (mobile) and monthly grid (desktop), as Quill and Rhythm render, one month grid at every width, as Folio does, or the shared `WeekGrid` (see [A week of slots](#a-week-of-slots)), which wires its own week buttons to them
- Meeting action components (reschedule, cancel, cancel_confirmed), or a `page_shell:` that takes them from `Shared.DefaultPages`

> No per-theme StateMachine module: the shared journey engine
> (`Shared.Journey`) owns the flow.

### Nice to Have
- Smooth transitions
- Accessibility features

## Using Shared Logic and Helpers

The theme system provides centralized handlers and helpers in `TymeslotWeb.Themes.Shared.*` to ensure consistency and reduce duplication.

> **You normally do not write any of the code in this section by hand.** The
> `use TymeslotWeb.Themes.Shared.SchedulingLive, wrapper: …, steps: …` macro wires up
> `mount/3`, `handle_params/3`, `render/1`, every `handle_info/2` (step components send
> their events to the LiveView as messages), `handle_async/3` (the week of slots), and the
> language and `navigate_to_step` `handle_event/3` clauses for you (see [Common Patterns](#common-patterns)).
> The subsections below document the underlying helpers the macro calls — read them
> to understand what is happening, or when you need to override a specific extension
> point. A real theme's `live.ex` is its `use SchedulingLive, wrapper: …, steps: …`
> line (with the aliases above it) plus an optional
> `handle_theme_event/3` override.

### LiveHelpers.Mount, StepEntry and Tracking

The macro's `mount/3` assigns the theme's journey (`:journey`) and calls `LiveHelpers.Mount.mount_scheduling_view/2`, and its `handle_params/3` calls `LiveHelpers.Mount.handle_scheduling_params/3` (which hands an arrival to `handle_scheduling_params/2`); both open the route on the moment the journey's navigator names (`Navigator.entry/3`) and show it with `Journey.Runtime.transition_to/3`, which runs the `enter/2` of each fact the moment collects (the facts use `LiveHelpers.StepEntry` for the calendar, the questions and the form; the meeting type uses it when a duration is picked). On the payment wait (`:awaiting_payment`) `handle_scheduling_params/2` applies nothing, so a URL patch on the same page cannot end the wait; only the payment webhook does. A page that reconnects while it waits goes back to the wait at mount, through a signed reference in its URL (`Shared.PaymentWait`). Step components bubble their events as `{:step_event, moment, event, data}`; the macro hands them to `Journey.Runtime.handle_step_event/4`, and an event it returns `:unhandled` for is dropped with a warning naming the theme, the moment and the event (once per name and page view), whatever the moment. A theme's own events (`theme:<name>`, below) never reach the engine: they go to `handle_theme_event/3`, from any moment.

### EventHandlers

`TymeslotWeb.Themes.Shared.EventHandlers` handles the page-level events outside the booking steps: the language switcher and the timezone search box.

**Key EventHandler Functions**:
- `handle_toggle_language_dropdown/1` - Toggle language selector
- `handle_close_language_dropdown/1` - Close language dropdown
- `handle_change_locale/3` - Change user locale
- `handle_timezone_search/2` - Filter timezone list

### InfoHandlers

`TymeslotWeb.Themes.Shared.InfoHandlers` handles async tasks like availability fetching. The macro's single `handle_info/2` asks `InfoHandlers.route/2` first; a message it returns `:unhandled` for is logged and ignored (`InfoHandlers.handle_unexpected/2`); a theme has no hook for messages.

**Key InfoHandler Functions**:
- `route/2` - Dispatch a mailbox message to its handler, or return `:unhandled`
- `handle_fetch_available_slots/4` - Fetch available time slots for a date
- `handle_load_slots/2` - Load slots for date selection
- `handle_availability_ok/3` - Process successful availability fetch
- `handle_availability_error/3` - Handle availability fetch errors
- `handle_close_dropdown/1` - Close dropdowns after delay

### SchedulingInit

`TymeslotWeb.Themes.Shared.SchedulingInit` provides two initialization helpers:

**`assign_theme_state/1`** — initializes all scheduling state in one call. The scheduling macro calls it at mount (through `LiveHelpers.Mount`), so a theme does not call it itself.

**`assign_base_state/1`** — lower-level; sets only the core socket fields shared across all flows. Use when you need fine-grained control or are not in a full scheduling context.

**Assigns from `assign_theme_state/1`** (superset of `assign_base_state/1`):
- `:duration`, `:meeting_type` - nil until selected
- `:week_start` - `:monday` or `:sunday`: the visitor's week start (from the region in their `Accept-Language` header), falling back to the organiser's Calendar Settings, settled by `assign_week_start/1` once the organiser is resolved. Render month-grid headings with `LocalizationHelpers.weekday_headings(@week_start)` and pass it to `CalendarHelpers.get_calendar_days/7` (the shared `MonthCalendar` block takes it as `first_day`); never hardcode them
- `:current_year`, `:current_month`, `:current_week_start`, `:calendar_today` - the calendar window, set by `CalendarHelpers.anchor_on_opening_day/1` in the visitor's timezone, the week anchored on `:week_start`
- `:month_availability_map`, `:month_availability_error`, `:availability_status`, `:availability_task`, `:availability_task_ref`
- `:week_slots`, `:week_slots_start`, `:week_slots_loading`, `:week_slots_error` - a week view's week of slots: nil until the view asks for one, the week last asked for, and the fetch's state (see [A week of slots](#a-week-of-slots))
- `:form`, `:touched_fields`, `:validation_errors`, `:saving` - booking form state
- `:client_ip`, `:submission_token`, `:meeting_types`
- Plus all assigns from `assign_base_state/1` below

`:theme_id` is assigned by the dispatcher before the theme mounts.

The calendar window is not set here. `LiveHelpers.Mount` sets `:current_year`, `:current_month`, `:current_week_start`, `:calendar_today` (the visitor's date when the calendar opened) and `:calendar_landing` (where the page itself last left the calendar, read by `CalendarHelpers.untouched?/1`) with `CalendarHelpers.anchor_on_opening_day/1` once `:user_timezone` is known, so the calendar opens on the first day the minimum notice (`:min_notice_hours`) leaves open in the visitor's timezone, today when there is none. Entering the schedule step reopens it with `CalendarHelpers.anchor_on_selection/1`: on the chosen day's month and week when there is one, whether linked with `?date=YYYY-MM-DD` or chosen on an earlier visit, otherwise on that opening day. A chosen day before the opening day or past the booking window is dropped there, and `NextAvailable` lands the booker on the first free day instead. Anything that positions the calendar on a date uses `CalendarHelpers.anchor_on/2`; do not assign `:current_year`, `:current_month` or `:current_week_start` by hand. A timezone picked in the picker (`NextAvailable.follow_timezone_change/1`) moves it only while it is still where the page left it: on the opening day with no day chosen, or on the day `NextAvailable` landed on, which is dropped and picked again for the new zone. A selected day that is outside the booking window in the new zone (already past there) is dropped and picked again too, whoever chose it. Choosing another meeting type moves it in the same way (`NextAvailable.follow_meeting_type/1`), so a type with less notice opens on its own first free day. A still-bookable day the booker clicked or linked with `?date=`, or a month or week they navigated to, stays. The month's availability, which is worked out per day in the visitor's timezone, is always refetched.

**Assigns from `assign_base_state/1`**:
- `:current_state` - Current step in the flow
- `:username_context`, `:organizer_profile`, `:organizer_user_id`
- `:selected_duration`, `:selected_date`, `:selected_time`
- `:available_slots`, `:loading_slots`, `:calendar_error`
- `:timezone_dropdown_open`, `:timezone_search`
- `:reschedule_meeting_uid`, `:is_rescheduling`, `:meeting_uid`, `:seat_token` (a booked group seat's management token, under which its own calendar entry is served; `PathHandlers.calendar_ics_path/1` and `google_calendar_path/1` build the confirmation step's links from these)
- `:name`, `:email`, `:submitting`, `:submission_processed`

### A week of slots

A theme with a week view renders `Shared.Components.WeekGrid` on its schedule step and gets the rest from the flow (`TymeslotWeb.Live.Scheduling.WeekSlots`). Nothing fetches a week until the grid asks with the canonical `load_week` event, which it sends itself while `:week_slots` is nil; a theme without a week view never sends it, so its page never fetches a week. From then on the flow keeps the week current: `prev_week`/`next_week`, a day the page lands the booker on in another week, a timezone change, a calendar sync and every arrival at the schedule step fetch the week on screen (`:current_week_start`) again, through `Offer.slots_for_range/4`, whose days are exactly what `Offer.slots_for_date/3` offers. The fetch is a `start_async/3` task named `{:week_slots, week_start}`: the flow cancels the one in flight before starting another, and applies a result only for the week last asked for. The dispatcher forwards `handle_async/3` to the theme as it does `handle_info/2`, and the macro generates the theme's clause, so a theme writes no callback for any of it. One click on a time sends `select_slot` with the day and the time: the flow selects both together (where `select_date` clears the time), loads that day's slots into `:available_slots` as a day pick does, and ignores a pair the loaded week does not offer, so the booking step and a reschedule see what they see after a day and a time click. From a week other than the one `NextAvailable` landed the booker on, the grid offers `first_available_week`, which moves the calendar back there (`CalendarHelpers.return_to_landing/1`). Paper is such a theme when its `calendar_view` option is `week`; `paper_week_journey_test.exs` books and reschedules through its week view.

### When the free times do not load

The month (`:month_availability_error`), the chosen day (`:calendar_error`) and a week view's week (`:week_slots_error`) can each fail to load: the host's calendar cannot be read, or its server needs longer than a visitor is kept waiting (`Tymeslot.Availability.Offer.HostCalendar`), in which case the read goes on without them and the next try usually finds it done. Every notice that says so carries `Shared.Components.RetryAvailability.retry_availability/1`, a "Try again" button that sends the canonical `retry_availability` to its `target`; the flow asks again for each of the three that failed. `SlotList`, `WeekGrid`, `MonthCalendar`, `DayChips`, `NextSlots` and `AgendaIndex` render it themselves; a theme that words a failure in markup of its own (Quill's `:error` slot, a month grid's notice) renders it there, passing the failure's text as `message` so that a calendar only the host can reconnect offers no retry.

### BookingFlow

`TymeslotWeb.Themes.Shared.BookingFlow` handles form validation and submission; field-touched state lives in `TymeslotWeb.Live.Scheduling.OrganizerHelpers`. The attendee fact (`Journey.Facts.Attendee`) routes the booking form's events to them, so a theme never calls them itself:

```elixir
# In Journey.Facts.Attendee
def handle(socket, :validate, data), do: BookingFlow.handle_form_validation(socket, data)

def handle(socket, :field_blur, field),
  do: {:noreply, OrganizerHelpers.mark_field_touched(socket, field)}

def handle(socket, :submit, data),
  do: BookingFlow.submit_booking(socket, data, &Runtime.transition_to/3)
```

**Key BookingFlow Functions**:
- `handle_form_validation/2` - Validate form fields in real-time
- `submit_booking/3` - Submit booking and transition to confirmation
- Both functions handle spam prevention, rate limiting, and error handling automatically

**Per-field inline errors**: `Shared.Components.BookingForm` renders its name, email and message inputs with per-field errors (`FormValidationHelpers.field_errors/2`, the pattern the auth and contact forms use), so a theme writes none of this for them. An input a theme adds to the booking step itself follows the same pattern: it passes its errors explicitly, and `phx-debounce="blur"` alongside `phx-blur="field_blur"`. The debounce suppresses the `phx-change` event until the field loses focus, and the blur event triggers per-field validation; without it, every keystroke fires a server round-trip:

```heex
<.input
  field={f[:name]}
  errors={FormValidationHelpers.field_errors(@validation_errors, :name)}
  phx-debounce="blur"
  phx-blur="field_blur"
  phx-value-field="name"
  phx-target={@myself}
/>
```

Errors only appear for fields the user has blurred (`touched_fields` MapSet), and clear automatically when the user corrects the input (validation returns `{:ok, ...}` → `validation_errors` becomes `%{}`).

### LocalizationHelpers

Always use `TymeslotWeb.Themes.Shared.LocalizationHelpers` for formatting dates, times, and durations to ensure they respect the user's locale:

```elixir
alias TymeslotWeb.Themes.Shared.LocalizationHelpers

# Result: "Wednesday, 15 March 2024 at 14:30 EST"
LocalizationHelpers.format_booking_datetime(@date, @time, @timezone)

# Result: "30 minutes" or "1 hour"
LocalizationHelpers.format_duration("30min")
```

### PathHandlers

Use `TymeslotWeb.Themes.Shared.PathHandlers` for internal navigation to preserve locale and theme settings:

```elixir
# Build a path that includes ?locale=... and ?theme=...
back_path = PathHandlers.build_path_with_locale(socket, socket.assigns.locale)
```

## Theme Customization Spec

Each theme declares what organisers can customise in a spec module that `use`s `Tymeslot.ThemeCustomizations.Spec`, named by `customization_spec:` in its Catalog entry. The spec is the only place the theme's customisation rules live:

| Callback | Purpose |
|---|---|
| `option_groups/0` | The option groups, in dashboard order: descriptors naming their module, e.g. `%{key: :palette, module: Options.Palette, schemes: [...]}` and `%{key: :background, module: Options.Background, kinds: [:gradient, :color, :image, :video], gradients: [...], images: [...], videos: [...]}` |
| `defaults/0` | The theme's defaults: what a customisation reads as for every setting it does not store (a new row, an organiser with none, a group added to the spec later), and what a group falls back to when its stored settings stop being accepted |
| `changeset/2` | Generated by `use`: every group's `changeset/3`, in order, rejecting any option or background kind the theme does not offer |
| `tokens/2` | Generated by `use` (`Specs.tokens/3`): every group's `tokens/4`, folded in declaration order, plus every group's media; stored settings plus per-page-view overrides to `%Tymeslot.ThemeCustomizations.Tokens{}` |
| `asset_fields/0` | Generated by `use`: every group's `asset_fields/1`; the settings that hold uploaded files, for upload handling and file clean-up. Each field belongs to the option group that declares it in `asset_fields/1`; an upload into it saves that group's `upload_changes/3`, limited to the group's own settings. A field is `:image`, `:video` (transcoded into variants by `VideoTranscoder`, one job per field) or `:captions` (a WebVTT file, served as `text/vtt` for a `<track>`); a theme may declare several video fields. |
| `onboarding_choices/0` (optional) | What the onboarding wizard offers: `%{group:, field:, setting:, choices: [%{value:, name:, swatch:}]}`, or `nil` to show no choice row. `use Spec` generates it from the palette group's `schemes:` (in that order, swatch = the scheme's primary); override it to offer something else |

A spec writes `option_groups/0` and `defaults/0`, and composes the shared groups (`Options.Palette`, `Options.Background` and those of [Shared option groups](#shared-option-groups)) rather than restating their rules; `QuillSpec` and `RhythmSpec` are the reference for the palette and background, `FolioSpec` for a palette of fixed-mode schemes with the font, radius and cover groups, the showcase theme's spec for the rest. A group is any module implementing `Tymeslot.ThemeCustomizations.OptionGroup` (`types/0`, `changeset/3`, `changes/3`, optionally `tokens/4`, `asset_fields/1`, `upload_changes/3` and `media/2`), handed its own descriptor on every call; shared code never branches on which group it is, so a theme's own option is one module listed in its spec. An option module that stores files implements `asset_fields/1` (the fields and their kinds) and `upload_changes/3` (what an upload into one of them saves, string-keyed, only the group's own settings); one that renders something implements `media/2`. `Specs.group(spec, module)` returns a spec's group for a module. `Spec` is only the contract, so `use Spec` costs a theme no compile-time coupling (it only checks, once the spec has compiled, that no two groups declare the same setting or share a `key:`, and fails the compile naming them); the questions asked of a spec (`group/2`, `for_theme/1`, ...) live in `Specs`. Keep it that way: a helper that calls another module belongs in `Specs`.

The onboarding wizard's colour row lists `onboarding_choices/0` in its order and saves a pick with `apply_option(profile_id, theme_id, group, %{"field" => field, "value" => value})`; a theme without a palette gets no row.

Each group lists the presets the theme offers: a palette group's `schemes:`, in the theme's presentation order (the onboarding wizard and the dashboard follow it), and a background group's `gradients:`, `images:` and `videos:`, in picker order (a missing list offers none of that kind). Writes are validated against the group's lists and the dashboard shows only them, so a preset added to the catalogue reaches a theme only once its spec lists it. `Options.Palette.schemes/1` and `Options.Background.presets/2` return a group's presets in order. Rendering resolves a stored preset from the whole catalogue.

A theme's settings are stored in the `settings` map of its `theme_customizations` row, not in columns of their own, so a theme with a different option set needs no migration. Each setting belongs to exactly one group: a spec two of whose groups declare the same setting, or share a `key:`, does not compile. The keys are those of the spec's option groups (`Specs.setting_types/1`: each group module's `types/0`); a key outside them is dropped on the next save, and an empty setting is left out rather than stored as `null`. Every read goes through `Specs.settings/2` (the booking page through `ThemeCustomizations.tokens/3`, the dashboard through `initialize_customization/2`, and the schema changeset every save starts from): for each group, its stored settings over the spec's defaults, kept when the group's own `changeset/3` accepts them and otherwise the group's defaults alone. So a value a group no longer accepts (a preset dropped from its list, a kind the theme stopped offering) costs that group its choice and never blocks a save of another group, and a group added to a spec after a row was saved starts from its defaults. A group that falls back drops the upload its stale settings named, and the next save deletes the file. `changeset/2` receives a schemaless changeset over the spec's types, holding those read settings as its data and a save's changes as changes, so it validates with plain `cast/3`, `get_field/2` and `add_error/3`; its errors reach the row's changeset under the setting's name. Writes pass the settings flat, beside the columns (`%{"theme_id" => "1", "background_type" => "video"}`), and templates never read them (they read `@theme_tokens`); dashboard panels read `customization.settings`, already read through `Specs.settings/2`. Each uploaded video's processing state is a column outside the settings, `video_processing_status`, keyed by its asset field (`%{"background_video_path" => "completed"}`): the upload marks its field `pending` and the field's transcoding job (unique per customisation and field) records `completed` or `failed`, each writing only its own entry.

Colours are validated by `Tymeslot.Utils.Colour.cast_hex/1`: `#RGB` or `#RRGGBB`, stored as lower-case `#rrggbb`.

A colour scheme (`Tymeslot.ThemeCustomizations.Presets.ColourSchemes`) is `%{name:, mode: :light | :dark, colors:, dark_colors:}`: `colors` is the set for `mode`, and a light scheme may carry `dark_colors`, its counterpart for a theme that follows the visitor's OS (a dark scheme has none). The eight schemes Quill and Rhythm offer are dark. The three tones (`neutral`, `cool`, `warm`) are light, each with `dark_colors`, and share one primary family, which an accent group replaces. A custom seed is derived in the same shape by `PaletteDerivation.derive_palette(seed, mode)` (`:dark` by default); a light derivation's `dark_colors` is the dark derivation of the same seed.

A palette group fills `dark_vars` only when it says `follow_os: true` and the resolved scheme is a light one with `dark_colors`; otherwise the page shows the scheme's own colours whatever the visitor's OS prefers. `seed_mode: :light` makes a custom seed derive a light palette (the default is `:dark`). A theme that follows the OS also declares `color-scheme: light dark` and its non-palette dark roles in its own CSS: `ThemeStyle` writes custom properties only. A palette that offers no preset schemes (`schemes: []`) stores its seed alone, with no scheme name beside it; the seed is the palette.

A spec's `tokens/2` turns the saved settings, plus per-request overrides, into a `%Tokens{}`: `vars` (the palette colours and contrast pairs as `--theme-*` custom properties, the palette's background as `--theme-canvas`, and the background option as `--theme-background`), `dark_vars` (the same for a visitor whose OS is in dark mode, written inside `@media (prefers-color-scheme: dark)`; empty for Quill and Rhythm), and `media`, a map of what the option groups resolve for the page to render, each group adding its own key through its optional `media/2` callback (`Specs.media/2` merges them; the background's is `:background`, a descriptor `%{kind: :gradient | :color | :image | :video, ...}` the theme wrapper renders). `use Spec` generates it as `Specs.tokens/3`, which folds each group's optional `tokens/4` callback over the spec's `option_groups/0` in declaration order: a group receives the `vars` and `dark_vars` the groups before it produced and returns what the next one receives. The palette (`Options.Palette.tokens/4`) adds its colours and contrast pairs, the background after it adds `--theme-background` (the canvas behind an image or video, so it is declared after the palette), and a group without `tokens/4` changes nothing; `Specs.media/2` then adds the media. Declaration order is therefore meaningful: a group that reads or rewrites another group's variables comes after it. Quill and Rhythm use it as generated. A spec with tokens of its own overrides `tokens/2` and starts from `Specs.tokens(__MODULE__, settings, overrides)`. Callers go through `ThemeCustomizations.tokens/3`, which falls back to the theme's defaults when nothing is saved.

A group added to `option_groups/0` therefore reaches the page without further wiring. A group of a theme's own that renders something (a logo, a cover image) returns it from `media/2` under a key of its own, already sanitised (`Validation.sanitize_path/1` for an uploaded file), and the theme's templates read `@theme_tokens.media[:key]`; a key is absent when nothing resolved.

A per-embed `?primary-color=` arrives in `tokens/2` as `%{primary_color: hex}`; a spec with a palette must honour it.

The contrast pairs (`--theme-on-primary`, `--theme-primary-solid`, `--theme-primary-solid-hover`, `--theme-on-accent`, `--theme-accent-solid`) come from `Tymeslot.ThemeCustomizations.ContrastTokens`: the ink is white or the palette's darker of `background` and `text`, whichever reads better, and the solid surface moves only as far as it must for 4.5:1. The rule works on light and dark palettes alike. `ContrastTokens.derive/1` never adjusts `--theme-primary` itself. Whether the primary reads as text on the card is `ContrastTokens.fit_text(colour, ground, min_ratio \\ 4.5)`: the colour's lightness walks away from the ground (towards white on a dark one, towards black on a light one) until the pair clears the ratio, and a colour that already does is returned unchanged. A light seed derivation fits its primary to its surface this way, and its secondary and accent to its ground at 3:1; a light preset scheme's own primary has to read on its card as it stands.

Every option change goes through `ThemeCustomizations.apply_option(profile_id, theme_id, option_key, %{"field" => ..., "value" => ...})`, which finds the group in the spec's `option_groups/0`, asks the group's module for the changes (`group.module.changes(field, value, group)`; `:error` refuses the choice), and saves them through the spec changeset. Only the change is saved; the rest of the row is what `Specs.settings/2` reads.

The dashboard's customisation panel (`ThemeCustomizationComponent`) renders one panel per `option_groups/0` entry: `ThemeCustomization.Panels.for_group/2` returns the theme's own panel for the group's module (its `option_panels:`), else the built-in panel of a shared group (`PalettePanel`, `BackgroundPanel`, whose tabs show the group's `kinds`, or one of those in [Shared option groups](#shared-option-groups)), and `Components.option_panel/1` renders it. Every option write is the `theme:set_option` event (`option`, `field`, `choice`, targeted at `@myself`), which calls `apply_option/4` with `%{"field" => field, "value" => choice}`. The wire param is named `choice`, not `value`: LiveView's client serialisation reads a button's native `value` IDL property and would otherwise overwrite `phx-value-value` with the empty string on every click. A panel is a function component module that `use`s `ThemeCustomization.Panel`: it defines `render/1` and overrides, where it needs to, the defaults `use` supplies for `ui/3` (what it shows between writes, such as the open background tab, the palette's seed picker or the custom-colour disclosure, on load and after each save of its group), `handle_ui/5` (any other `theme:*` event carrying `phx-value-option`, answered with new state, a write, or `:ignore`) and `telemetry/3` (the event name and rate-limit label of a write). The component keeps that state per group and spreads it into the panel's assigns; it has no clause for any particular panel. Every field in the spec's `asset_fields/0` gets an upload input of its own, named after it (`@uploads.background_image_path`), declared by `AssetUploads`. An upload form, the background pickers' or a panel of a theme's own, sends `upload_asset` on change, which LiveView needs to validate the selection; the upload starts on selection, and its progress callback saves it through `attach_asset/4` once it finishes. A new option type of one theme's own needs an `OptionGroup` module and a panel module, named in the theme's `option_panels:`; neither touches a shared file. A group several themes share lives under `theme_customizations/options/` with its panel beside `PalettePanel`, in the built-in map of `Panels`. The upload form of every image field, the background's included, is `Pickers.ImageUpload.image_upload/1` (`id`, `field`, `uploads`, `myself`).

### Shared option groups

Besides the palette and the background, `lib/tymeslot/theme_customizations/options/` holds seven shared groups the lighter themes are built from: `colour_mode`, `accent`, `font`, `radius`, `density`, `logo` and `cover`. A spec declares each like any other group, with its configuration in the descriptor. Each emits its variables through `tokens/4`, which the generated `tokens/2` folds in declaration order (above), so their order in `option_groups/0` matters. The canonical order is `palette`, `colour_mode`, `accent`, `font`, `radius`, `density`, `logo`, `cover`, `background`. A customisation saved before the theme offered a group reads the spec's `defaults/0` for it (`Specs.settings/2`); a group's `default:` is also what it falls back to for a missing or unknown stored value.

| Group | Descriptor | Setting | Emits |
|---|---|---|---|
| `Options.ColourMode` | `%{key: :colour_mode, module: Options.ColourMode, default: "auto"}`, right after a palette group with `follow_os: true` and `seed_mode: :light` that lists light schemes only (a dark seed or scheme has no light set to choose; `SpecTest` checks it) | `colour_mode`: `light`, `dark` or `auto` | chooses between the palette's sets: `light` keeps `vars` and drops `dark_vars`, `dark` puts the dark set over `vars` and drops `dark_vars`, `auto` keeps both (the dark set then sits inside `@media (prefers-color-scheme: dark)`); and `--theme-color-scheme` (`light`, `dark`, `light dark`) in `vars`, which the theme's CSS reads as `color-scheme: var(--theme-color-scheme)` |
| `Options.Accent` | `%{key: :accent, module: Options.Accent, presets: [ids], default: id}`, after the palette | `accent`: an id from `presets:` (the catalogue is `Presets.Accents`) or a custom `#rrggbb` | the primary family (`--theme-primary`, `--theme-primary-hover`, `--theme-on-primary`, `--theme-primary-solid`, `--theme-primary-solid-hover`) in `vars`, and in `dark_vars` when the palette produced any; `--theme-primary` is fitted as text on that set's card (`ContrastTokens.fit_text/3`), its surface or, where that is translucent, its canvas. A `?primary-color=` override wins over the stored accent and is fitted the same way |
| `Options.Font` | `%{key: :font, module: Options.Font, presets: [ids], default: id}` | `font`: an id from `presets:` (the catalogue is `Presets.Fonts`: `system`, `inter`, `plex`, `classic`, `literary`, `editorial`, `quiet`) | `--theme-font-family: var(--font-stack-<id>)` and `--theme-font-heading: var(--font-heading-<id>)` in `vars`, never a family name; the stacks are defined for every id in `scheduling/shared/fonts.css` |
| `Options.Radius` | `%{key: :radius, module: Options.Radius, default: "soft"}` | `radius`: `sharp`, `soft` or `round` | the radius roles `--radius-control` and `--radius-card` in `vars`: `2px`/`4px`, `8px`/`12px`, `999px`/`20px` |
| `Options.Density` | `%{key: :density, module: Options.Density, default: "comfortable"}` | `density`: `comfortable` or `compact` | `--density` in `vars`: `1` or `0.75`, the factor the theme's spacing multiplies |
| `Options.Logo` | `%{key: :logo, module: Options.Logo}`, no configuration | `logo_path`: an uploaded image, which arrives only through an upload into that field (replacing and deleting the previous one); the one choice is removing it (`theme:set_option` with field `logo_path` and an empty choice) | no variables; `media[:logo]` is `%{src: url}`, sanitised as an uploaded background's URL is, and absent without a logo |
| `Options.Cover` | `%{key: :cover, module: Options.Cover, presets: [ids], default: id}` | `cover_value`: an id from `presets:` (the catalogue is `Presets.Covers`: four reuse the background images under the same ids and names, three are covers of their own) or `"custom"`, and `cover_path`: an uploaded image. Choosing a preset drops an uploaded cover and deletes its file; an upload into `cover_path` makes it the custom cover | no variables; `media[:cover]` is `%{src: url, preset: id}` for a preset or `%{src: url, preset: nil}` for an upload, the descriptor's `default:` while nothing is stored, and absent when the stored value resolves to nothing |

Each has a built-in dashboard panel beside `PalettePanel` in `live/dashboard/theme_settings/theme_customization/`, in the built-in map of `Panels`, so a theme that declares one names nothing in `option_panels:`: `ColourModePanel` (the three modes), `AccentPanel` (the group's presets and a custom colour), `FontPanel` (the group's fonts by name, each in its own face: the dashboard's `app.css` imports `shared/fonts.css`), `RadiusPanel`, `DensityPanel`, `LogoPanel` (the stored logo, an upload and its removal) and `CoverPanel` (the group's covers and an upload). Which of them a shipped theme offers is its spec's `option_groups/0`; the showcase theme declares them all (see [Test-only themes](#test-only-themes)).

### A theme with options of its own

Check the shared parts first. The seven [shared option groups](#shared-option-groups), each with its built-in panel, offer colour mode, accent, font (the stacks of [Fonts](#fonts)), radius, density, a logo and a cover image; a week view is the shared `WeekGrid` and the flow's week of slots ([A week of slots](#a-week-of-slots)); the organiser's headline and bio are `ProfileIntro` ([Shared Components](#shared-components)). A group of your own is for what none of them offers.

A theme is not limited to the shared palette and background, and adding an option of its own changes no shared module. The fixture theme under `test/support/fixture_theme/` (registered in the test build only, see [Test-only themes](#test-only-themes) below) is the smallest complete example: a light palette with no preset schemes, no background, and an `Emblem` group with a choice, an upload and a media entry, shown in the dashboard by a panel of its own. A group of your own is four pieces:

1. **A module implementing `Tymeslot.ThemeCustomizations.OptionGroup`** (`emblem.ex`), with the callbacks described above: `types/0`, `changeset/3` (reading its configuration from the group descriptor), `changes/3` (`:error` for a field it does not have) and, only when it needs them, `asset_fields/1`, `upload_changes/3` and `media/2`. Every group of every theme writes into the one `settings` map of a customisation row, so prefix the setting names with the theme's key (`fixture_emblem_shape`, `fixture_emblem_path`); a name another group of the spec already stores fails the spec's compile.
2. **A descriptor in the spec's `option_groups/0`** (`fixture_theme_spec.ex`): `%{key: :emblem, module: Emblem, choices: ["round", "square"]}`. `key` names the group in `theme:set_option` and `apply_option/4`; every other key is the group's own configuration, handed back to each callback as `group`. `use Tymeslot.ThemeCustomizations.Spec` folds the group into the generated `changeset/2` and `asset_fields/0`, `Specs.setting_types/1` picks up its `types/0`, and `Specs.media/2` its `media/2`, so templates read `@theme_tokens.media[:emblem]` with no further wiring.
3. **Its custom properties, if it has any.** A group that sets variables implements `tokens/4`, taking and returning `%{vars:, dark_vars:}`, and the generated `tokens/2` picks it up in declaration order (after any shared group whose variables it reads). A spec may instead override `tokens/2`, start from `Specs.tokens(__MODULE__, settings, overrides)` and merge its variables in, which is what the fixture does with `Emblem.vars/2` (`--fixture-emblem-radius`, a name of the theme's own; use a contract token's name only to set that token), finding its descriptor with `Specs.group(__MODULE__, Emblem)`.
4. **A dashboard panel** (`emblem_panel.ex`): a function component module that `use`s `TymeslotWeb.Dashboard.ThemeSettings.ThemeCustomization.Panel` and defines `render/1`, registered on the theme with `use TymeslotWeb.Themes.Core.Theme, option_panels: %{Emblem => EmblemPanel}` (see the dashboard paragraph above for the assigns, the `theme:set_option` write and the optional UI-state callbacks; the fixture keeps no UI state). An upload is a form with `phx-change="upload_asset"` (targeted at `@myself`) around `<.live_file_input upload={@uploads[field]} />`. A group with no panel of the theme's own gets a built-in one only if it is a shared group (`Options.Palette`, `Options.Background`, `Options.Logo`, `Options.Cover`, `Options.ColourMode`, `Options.Accent`, `Options.Font`, `Options.Radius`, `Options.Density`); for any other group `Panels.for_group/2` raises, naming the fix.

A theme's own booking-page behaviour is an event of its own, not a new canonical one: a step template sends `phx-click="theme:<name>"` with `phx-target={@myself}`, `Shared.StepEvents` forwards it, and the theme's `live.ex` handles `<name>` in a `handle_theme_event/3` clause, followed by a catch-all clause calling `super/3` (see [Event Communication Pattern](#6-event-communication-pattern); the fixture's overview step sends `theme:ping`).

`test/tymeslot_web/themes/theme_openness_test.exs` drives each of these through the real routes, and fails if any file under `lib/` or the non-test config names the fixture or the showcase theme.

### Test-only themes

`config :tymeslot, :extra_themes` in `config/test.exs` registers themes that exist only in the test build: each entry is a set of catalogue facts plus the theme's `:module`, which `Catalog` and `Registry` read with `Application.compile_env/3` (default `[]`). Never set `:extra_themes` in any other config. The test build has five such themes and one test-only spec with no theme:

- **The fixture** (id `"99"`, `test/support/fixture_theme/`): the worked example of a theme of its own (a light palette stored as a seed alone, following the OS, and the `Emblem` group above), a second group of its own, `Clips` (two videos and the intro's captions, proving a theme with several videos), and a voice for six shared booking lines (`voice.ex`), and the smallest theme built on the shared parts. Its `page_shell` gives it the default meeting, poll and payment pages; its overview renders `ProfileIntro` and sends `theme:ping`; its schedule step renders the shared `WeekGrid` and its booking step `BookingForm`. So the week of slots, booking and rescheduling through it, and the organiser's headline and bio are exercised through a real booking page (`week_slots_flow_test.exs`, `week_grid_journey_test.exs`, `profile_intro_journey_test.exs`).
- **The showcase** (id `"97"`, `test/support/showcase_theme/`): declares all seven [shared option groups](#shared-option-groups) in the canonical order (`palette` over the light tones following the OS, `colour_mode`, `accent`, `font`, `radius`, `density`, `logo`, `cover`, then Quill's `background`), and borrows the fixture's live view (its steps, and its wrapper, which renders the logo and cover media when a spec resolves them) and its `page_shell`. Its dashboard panels, uploads and booking-page tokens and media are proved through the real routes, each group alone and all of them together (`showcase_theme_test.exs`).
- **The journey fixtures** (`test/support/journey_fixtures/`, spec `Tymeslot.Test.JourneyFixtureSpec`, helpers `Tymeslot.JourneyFixtureHelpers`): four themes whose journeys are their own, the worked examples of composing one from the shared navigators and blocks. **Fixture Scroll** (`"96"`) is `Continuous`: a masthead with the `SummaryBar`, the meeting types, the questions before the calendar, `MonthCalendar` and `SlotList`, the details (`scroll_journey_test.exs`, `scroll_paid_return_test.exs`, `scroll_locale_switch_test.exs`: questions first, the token made only when the attendee moment opens, the focus, a paid booking's return in an embed, a language switch). **Fixture Talk** (`"95"`) is `Transcript`: the meeting type chosen for an organiser who offers only one (`defaults: [meeting_type: :only]`), the meeting type's questions (`ask`, before the day), a "which day?" moment with `DayChips`, the times, the details, with Edit on answered moments (`talk_journey_test.exs`). **Fixture Express** (`"94"`) is `Paged` and time-first: one moment collecting the meeting type (defaulted to the first) and the slot through `NextSlots`, with a type switcher, then one collecting the answers and the attendee, which asks the questions above the details (`express_journey_test.exs`). **Fixture Two** (`"93"`) is `Paged` in two screens: `offer` collecting the meeting type, then `pick` collecting the slot, the answers and the attendee, which opens the details once the time is picked and asks every question above them, sent with the one submit (`two_journey_test.exs`). Their moments live in `journey_fixtures/moments/` and are shared where they can be (`Offer`, `Ask`, `You` and `Confirmation`); a shared moment renders its root through `Markup.moment_root/2`, an `<li>` on a transcript and a `<section>` otherwise, because a stateful moment component needs a static root tag. Each fixture's `live.ex` and `theme.ex` are one module per file. On a direct or private link their meeting-type moments name the chosen type alone (`Markup.revisitable?/1`).
- **`Tymeslot.Test.ThemeCustomizations.GroupsSpec`** (`test/support/theme_customizations/groups_spec.ex`): a spec registered with no theme, declaring the palette over the tones and the five groups that emit variables (`colour_mode`, `accent`, `font`, `radius`, `density`) in the canonical order, for the tests of `Specs` and of the contrast rules that need no page (`groups_spec_test.exs`, `accent_contrast_test.exs`).

The default pages' test ids carry each theme's own key (`showcase-payment-processing`), which is what the payment return suite tells themes apart by. Every test-only theme's `ThemeTestMatrix` entry says `fixture: true` (the journey fixtures' also `journey: :custom`), so the suites tied to the shipped themes' own design, the e2e embed matrix and `theme_production_checklist_test.exs` (all `ThemeTestMatrix.ids()`, the shipped themes only: a test theme is no release candidate) skip them, while the booking, approval and race suites and the contract suites (`registered/0`, `registered_ids/0`) cover the test themes `"93"` to `"99"`. SaaS's test build inherits the entries and compiles Core's `test/support`, so they exist there too.

## Meeting Management Integration

`use TymeslotWeb.Themes.Core.Theme` generates `render_meeting_action/2`, which dispatches each action to the theme's own module:
- `:reschedule` to `Meeting.Reschedule`
- `:cancel` to `Meeting.Cancel`
- `:cancel_confirmed` to `Meeting.CancelConfirmed`

These modules reside in `lib/tymeslot_web/themes/[theme_name]/meeting/`, each with a `render/1`. A theme with a `page_shell:` writes none of them: its meeting pages are `Shared.DefaultPages`, the shared `MeetingPageBodies` inside its shell.

## Common Patterns

### Modular LiveView Architecture

Modern themes follow a layered architecture that keeps the LiveView thin and maintainable:

#### 1. **SchedulingLive Macro**

All common LiveView callbacks are provided by the shared macro — no per-theme boilerplate needed:

```elixir
defmodule TymeslotWeb.Themes.Aurora.Scheduling.Live do
  @moduledoc """
  Aurora theme scheduling LiveView: the shared booking flow in Aurora's
  wrapper and step components.
  """

  alias TymeslotWeb.Themes.Aurora.Scheduling.Components.{
    BookingComponent,
    ConfirmationComponent,
    CustomQuestionsComponent,
    OverviewComponent,
    ScheduleComponent
  }

  alias TymeslotWeb.Themes.Aurora.Scheduling.Wrapper

  use TymeslotWeb.Themes.Shared.SchedulingLive,
    wrapper: &Wrapper.aurora_wrapper/1,
    steps: %{
      overview: OverviewComponent,
      schedule: ScheduleComponent,
      questions: CustomQuestionsComponent,
      booking: BookingComponent,
      confirmation: ConfirmationComponent
    }
end
```

The macro generates `mount/3`, `handle_params/3`, `handle_info/2`, `handle_event/3`, `handle_async/3`, `render/1` and `__journey__/0` (the theme's `%Journey{}`). `render/1` puts the moments the journey shows inside your wrapper, and also handles the organiser-not-ready message, the outcomes (the `:awaiting_payment` screen among them) and an unknown state. The aliases must come before `use`; the macro resolves them in your module's own environment, so the compile-time checks and run time agree.

#### 2. **Journeys: facts, moments and navigators**

The booking flow is shared and described as data (`TymeslotWeb.Themes.Shared.Journey`); there is no per-theme state machine, and a theme never writes transitions.

**Facts** are what a booking needs: `:meeting_type`, `:length` (only when the meeting type offers several lengths and the journey has a moment asking it; the slot then needs it, and without such a moment the type is booked for its primary length), `:slot`, `:answers` (only when the meeting type has custom fields) and `:attendee` (the booking form, its location and its guests). Each is a module that `use`s `Journey.Fact`: `requires/1` (the facts that must be known first; the answers need only the meeting type, so questions may come before the calendar), `may_require/0` (the facts only some bookings need first, as the slot needs the length and the attendee the series and the answers; a journey that collects one must collect it earlier, or the theme does not compile), `required?/1`, `known?/1`, the canonical events it owns and `handle/3`, `enter/2` (what showing a moment that collects it sets up), `continue/1` (whether the booker may move on: done, stay, or an error the page flashes), `back/1`, `revisitable?/1`, and optionally `default/2` with `default_strategies/0` (the meeting type takes `:first`, `:shortest` and `:only`, the type of an organiser who offers exactly one; with several, the visitor chooses). A fact works on the LiveView's own assigns; there is no separate session. `config :tymeslot, :extra_booking_facts` adds fact modules to `Journey.facts/0`.

**A journey** groups the facts into moments, each a LiveComponent the theme writes, and names its outcomes. `use SchedulingLive, steps: %{…}` is the classic journey (`Journey.classic/1`: `overview` collects `[:meeting_type]`, an optional `length` step `[:length]`, `schedule` `[:slot]`, an optional `series` step `[:series]` (a meeting type offering a series; the moment's body is `TymeslotWeb.Themes.Shared.SeriesChooser.chooser/1`, its heading and the line under a way on not yet open `SeriesChooser.heading/1` and `next_hint/1`, the booking form's summary and the confirmation's sessions `SeriesSummary`, all made of `SeriesParts` and styled by `shared/components/series.css` plus the theme's own rules; a journey of its own places a moment collecting `:series` after the one collecting `:slot`, or collects it beside the slot and the details on one moment, as Paper does, where the runtime enters it once the time is known), `questions` `[:answers]`, `booking` `[:attendee]`, on `Navigators.Paged`). Any other journey is written out:

```elixir
use TymeslotWeb.Themes.Shared.SchedulingLive,
  wrapper: &Wrapper.aurora_wrapper/1,
  journey: [
    navigator: Paged,
    moments: [
      {:offer, collects: [:meeting_type], component: OfferComponent},
      {:ask, collects: [:answers], component: QuestionsComponent},
      {:when, collects: [:slot], component: WhenComponent},
      {:you, collects: [:attendee], component: YouComponent}
    ],
    outcomes: %{confirmation: ConfirmationComponent, awaiting_payment: :shared}
  ]
```

A moment may settle a fact it collects without asking: `{:now, collects: [:meeting_type, :slot], component: NowComponent, defaults: [meeting_type: :first]}`. A `defaults:` entry is checked when the theme compiles and applied when the moment opens (see *Opening a moment* below), to each defaulted fact nobody has chosen. `Journey.build!/2` checks the journey while the theme compiles and fails the build naming each problem: an unknown fact, a fact collected before one it needs (or the attendee before the answers), a fact collected twice, the meeting type, the slot or the attendee collected by no moment, no moment collecting the answers (any meeting type may have questions, so every theme must be able to ask them), a moment or outcome that is not a LiveComponent, a default the moment or its fact cannot take.

**A navigator** (`Journey.Navigator`) decides how the moments meet the screen: `entry/3` (the moment each route opens on: the overview route on the first moment, `/:slug` on the first collecting the slot, `/book` on the first collecting the attendee), `visible/2`, `continue/2` and `back/2` (the canonical `next_step` and `back_step`) and `go_to/3` (the step indicator). `Navigators.Paged` shows one moment per screen. Next asks each needed fact of the current moment `continue/1` and shows the next moment with a fact the booking needs; Back asks their `back/1`, then returns to the previous such moment when its facts are all `revisitable?/1` (the overview only for a booker who came through it). The step indicator numbers the moments with a needed fact from 1 and only moves back, to a moment Back could also reach; on the payment wait (`:awaiting_payment`) it moves nowhere, since only the payment webhook ends that wait. While an outcome is on screen no moment is visible.

**The runtime** (`Journey.Runtime`) routes each `{:step_event, moment, event, data}`: `next_step` and `back_step` from the current moment to the navigator, `schedule_another` from the confirmation to `restart/1` (which keeps only the meeting type, see *Restart* below, and starts again on the overview for a booker who came through it, and otherwise on the schedule of the same meeting type, where its own link opens), the timezone picker's events (`Journey.Ambient`) from a visible moment, and a fact's event to that fact when the moment it came from is visible, collects the fact, the booking needs the fact, the facts it needs are known and, when the moment is not the current one, the fact may be revisited. So a fact's event must be sent from a moment that collects that fact: a moment that only shows a picker of days for the moment after it points the picker's `target` at that moment (the Talk fixture's day chips target `#time-step`). Anything else is dropped with a warning. A page without a journey (meeting management, poll voting) takes none of them. `:current_state` names the moment or outcome on screen; for the classic journey the keys are the old step names, so templates and CSS reading it keep working.

A change every theme's booking needs belongs in a fact, a navigator or the runtime, never in a theme.

##### `Navigators.Continuous` and `Navigators.Transcript`

Two navigators show several moments at once. Both show every moment the booking has reached, in journey order, up to and including the first one with a fact still to collect, and both open the next moment by themselves once its turn comes, with no Next press (`Journey.Progress.reached/3`, shared by the two in `Navigators.Reveal`). A moment declared with `collects: []` (a masthead, a "which day?" prompt) is `:open` once reached; a moment none of whose facts this booking requires (the questions of a meeting type that has none) is passed over, as `Paged` passes it over; the rest are `:done` or, for the first still to complete, `:current`. Each visible moment's component receives `moment` and `moment_state` and renders its root with `id="<moment>-step"`. While an outcome is on screen no moment is visible and nothing moves.

- **`Continuous`** keeps the moments on one page in `<div class="journey journey--continuous">`. A done moment stays usable where it is; `back/2` only steps back inside the current moment (the questions wizard), and `go_to/3` changes nothing. `Blocks.SummaryBar` links back to each moment.
- **`Transcript`** is a conversation in `<ol class="journey journey--transcript" aria-live="polite" aria-relevant="additions">`, so its moments render an `<li>` root and each one added is announced politely. An answered moment is changed by **Edit**: a control sending `navigate_to_step` to the LiveView (no `phx-target`) with `phx-value-step` the moment's key and `data-intent="edit"`; `go_to/3` forgets what the moment collected and every fact depending on it (`Journey.Runtime.clear/2`, each fact's `clear/1`), so the moment is current again and every moment after it, the attendee moment with its submission token among them, leaves the list. `back/2` from the start of the current moment edits the last answered one. A moment whose facts may not be revisited (see *Meeting-type lock*) is never edited.

A moment's component is a stateful LiveComponent, so its root must be one static tag (`<li>`, `<section>`), never a `.dynamic_tag`. A moment shared by journeys of different navigators writes that root once, as the fixtures do with `Markup.moment_root/2`. A function component such as `Journey.Components.moment_heading/1` may use a dynamic tag inside it.

**Opening a moment** (`Journey.Runtime.open_moment/3`) applies its `defaults:` to each defaulted fact nobody has chosen (the fact's `default/2`), runs `enter/2` of each fact it collects that the booking requires, and records it in `:journey_opened`; a navigator showing several moments enters each once while it stays shown, and again after it closed and reopened. A fact waiting on a prerequisite that the same moment collects and that is not yet known (the attendee beside the slot on one screen) is put off and entered, with the parameters its moment opened with, as soon as that prerequisite is known (`Journey.Runtime.enter_ready/1`, after every step event); a prerequisite collected by another moment never puts a fact off. So the submission token is created when the attendee moment opens, or, on a screen that also picks the time, once the time is picked, and a new one when the moment opens again. A moment's side effects belong in its facts' `enter/2`, never in its component.

**Focus.** When an event makes another moment current, the runtime sets `:journey_focus` to it, on every navigator: Next, Back and the step indicator in either direction, and a choice that moves the page on to a later moment. Render each moment's heading with `Journey.Components.moment_heading/1`, which takes the focus (and so scrolls the moment into view) only then, never on page load or after a reconnect; a paged theme renders it as the heading of the moment's screen. `Journey.Components.frame/1` is the navigator's frame, which `SchedulingPage` renders around the moments; `Paged` has none, so a paged theme's DOM is unchanged. A navigator that reveals moments by itself implements the optional `settle/2` (the runtime calls it after a moment is entered and after every fact or ambient event) and may name its frame with the optional `frame/0`. A navigator that moves only on Next and Back implements the optional `resume/4` instead, which resumes on the moment a URL names (`step`) once the route's entry is shown; `Paged`'s lands there when the URL's choices reach it.

Shared code asks the journey, never a step name: `Progress.collecting_now?(assigns, :slot)` (the page lands the visitor on their first free day only on the moment collecting the slot), `Progress.at_or_before?(assigns, :slot)` (a calendar sync refreshes the chosen day's times, and drops a chosen time no longer among them, only until the visitor has moved past that moment), `Progress.moment_for(journey, :attendee)` (an expired payment returns there; a lost slot returns to the moment for `:slot`; a `/book` link with questions still to answer goes to the moment for `:answers`).

**Defaults and questions.** `Journey.build!/2` refuses a journey in which no moment collects `:answers`: any meeting type may have questions, so every theme must be able to ask them. A moment may collect them beside the attendee, and the details form's submit then sends both: there the answers are no prerequisite of the form's events (`Facts.Attendee.requires/1`, `Facts.Answers.beside_attendee?/1`), and the submission validates them, books nothing if one fails and records the failing questions in `:refused_questions` (on every submit, so they show beside the form's own errors and survive its validation). Such a moment asks the questions one at a time with Continue before it shows the form (Fixture Express), or all at once above it (Fixture Two): every shared input sends its question's id (`question`), so an answer reaches its own question whichever is on show, and `CustomQuestions.Events.all_questions/1` gives each question with its answer and the error to show under it. A screen showing them all renders each through `Inputs.Renderer` with `autofocus={false}` and drops the `next_step` a question's form sends on Enter, so the questions never step and Back leaves the moment.

**Answers are known once confirmed.** `Answers.known?/1` holds only once the visitor has confirmed the answers with Continue, or the answers are skipped, or the meeting type has no questions. Answers that merely validate would close the questions mid-way on a page that moves on by itself. The exception is a moment that also collects `:attendee`: it has no Continue of its own for the questions, so there answers that validate count. Editing a confirmed answer asks for Continue again.

**Meeting-type lock.** On a direct or private link (`entered_via_overview` not true) the meeting type cannot change from any moment: the runtime refuses `select_duration` from an answered moment, and `Facts.MeetingType` refuses it on the current one (a moment collecting the type beside the slot), so a crafted event cannot reach the organiser's other types, private ones included. A theme's moment must therefore render only the chosen type then, never the organiser's list (`Journey.revisitable?/2` tells a moment whether it may offer a change).

**Restart.** "Schedule another" (`Runtime.restart/1`) keeps only the meeting type. The answers, the details and the previous booking's `meeting_uid` are cleared, and a paid booking's payment wait is forgotten (`Runtime.forget_payment_wait/1`), so a repeated payment notice cannot move the next booking.

**Language switcher.** The wrapper shows it on the journey's first moment (the classic overview, as before) and, on a `Continuous` or `Transcript` page, on every moment and outcome except `:awaiting_payment` (`Customization.Helpers.prepare_wrapper_assigns/1`, given the journey by `SchedulingPage`). A switch reloads the route the visit started on. On these journeys (`Reveal.journey?/1`) it carries the meeting type, the day, the time and `visitor_timezone` through the redirect, and the page lands back where the visitor was; on an outcome it carries nothing. A carried time that is no longer free, or whose day fails to load, is dropped. Answers and details typed but not submitted are not carried.

**Choices in the URL.** After every choice the page patches its own URL (`ChoicesInUrl.sync/1`, replacing the history entry) to carry the same parameters, on the route the visit started on, with the page's other query (an embed's, a preview's, a reschedule's) kept: the meeting type, the length (`minutes`), the day, the time and `visitor_timezone`, and on a `Paged` journey the moment on screen as `step`. A reconnect mounts the LiveView again from that URL, so it lands where the visitor was; the details form comes back through LiveView's form recovery, with the guests and the location, which `GuestField` and `LocationField` post with it (`form="booking-form"`), so render them only where `BookingForm` is on the page. The confirmation's URL carries no choice; the payment wait's keeps them, beside the reference a reconnect finds the wait by (`payment_token`, `Shared.PaymentWait`), which goes as soon as the wait ends. `handle_params/3` recognises the page's own patch (`ChoicesInUrl.own_patch?/2`) and applies none of it, so a choice never enters its moment again. A theme's step components need nothing for this.

**One module per file.** Define a journey's moments, outcomes and navigator one module per file. `Journey.build!/2` waits for each component while the theme compiles, and a wait is given up for a module defined later in a file whose earlier modules are themselves waiting (the comment in `lib/tymeslot_web/themes/shared/journey.ex` has the detail).

**The address follows the facts.** On a declared journey (`journey:`; `Journey` `url: :facts`) the page's address follows what the booking knows, whatever the screen: `/:username` with no meeting type, `/:username/:slug` with one, `/:username/:slug/book` once the day and the time are, `/:username/thank-you` on the confirmation (`PathHandlers.facts_path/1`). After every step event `Journey.Runtime.follow_url/1` patches the address there with `replace: true`, keeping the page's own parameters (`PathHandlers.facts_query/1`: never `date`, `time` or `duration`, never a confirmation link's `name`, `email` or `meeting_uid`, and no reschedule once it is abandoned), so the browser's Back leaves the page instead of walking back through its moments. The patch's `handle_params` is recognised as the page's own and enters nothing again. An embedded page's payment wait stays at `/book`, where its address does carry the choices, with the reference to the wait (see *Choices in the URL*); the payment webhook moves it on to `/thank-you`. A socket that already redirects or patches (a restart dropping a reschedule from the address) is left alone. A reload is an arrival at that address, and the address keeps less than the page did: after a type chosen on the overview it opens on that type's own page, without the other types; at `/book` it opens where the type's own link does, asking for the time again (a moment that collects the time and the details shows its time picker; any other journey is sent back to `/:username/:slug`), since the day and the time are not in the address; at `/thank-you`, which names no booking, it sends the visitor to the start (`/:username` with the page's own query), never showing an empty confirmation and never putting a name or an email in the address. The language switch rebuilds from the route the visit started on (`:entry_action`), not from the address, carrying the choices: a deviation from the spec's rule, kept so a type chosen on the overview stays changeable. "Schedule another" resets that route to the one the booking starts again on, which is the overview when no meeting type is known. The classic `steps:` journey keeps the route it arrived on (`url: :route`). `Journey.build!/2` refuses any other `url:`.

#### 3. **Wrapper Component**

The wrapper provides the theme's background, its layout and its class names around the three parts of the shared `ThemeShell` (the root with the customisation styles, the chrome, the theme extensions):

```elixir
defmodule TymeslotWeb.Themes.Aurora.Scheduling.Wrapper do
  use Phoenix.Component

  alias Tymeslot.Themes.Catalog
  alias TymeslotWeb.Themes.Shared.Components.{LegalLinks, ThemeShell}
  alias TymeslotWeb.Themes.Shared.ThemeStyle

  import TymeslotWeb.Themes.Shared.Customization.Helpers, only: [prepare_wrapper_assigns: 1]
  import TymeslotWeb.Themes.Shared.VideoSources, only: [video_sources: 1]

  attr :theme_tokens, :any, default: nil
  attr :locale, :string, default: nil
  attr :current_state, :atom, default: nil
  attr :language_dropdown_open, :boolean, default: nil
  attr :organizer_user_id, :integer, default: nil
  attr :should_show_branding, :boolean, default: false
  attr :show_language_switcher, :boolean, default: nil
  attr :owner_preview, :boolean, default: false
  attr :demo_mode, :boolean
  attr :legal_links, :map, required: true
  slot :inner_block, required: true

  def aurora_wrapper(assigns) do
    # Derives @background, @has_video_background, @show_language_switcher
    assigns = assigns |> prepare_wrapper_assigns() |> assign(:theme_id, theme_id())

    ~H"""
    <ThemeShell.theme_shell class="aurora-theme-wrapper theme-3" locale={@locale} theme_tokens={@theme_tokens}>
      <:background :if={@has_video_background}>
        <div class="video-background">
          <video autoplay muted loop playsinline preload="metadata" poster={@background.poster}>
            <.video_sources sources={@background.sources} />
          </video>
        </div>
      </:background>
      <div
        class="aurora-content theme-grid"
        {ThemeShell.style_attrs(ThemeStyle.inline_background(@background))}
      >
        <div class="aurora-content__main">
          <ThemeShell.chrome
            language_class="aurora-language-switcher"
            locale={@locale}
            language_dropdown_open={@language_dropdown_open}
            show_language_switcher={@show_language_switcher}
            owner_preview={@owner_preview}
          />
          {render_slot(@inner_block)}
        </div>
        <ThemeShell.extensions
          theme_id={@theme_id}
          organizer_user_id={@organizer_user_id}
          should_show_branding={@should_show_branding}
          {Map.take(assigns, [:demo_mode])}
        />
        <LegalLinks.footer links={@legal_links} />
      </div>
    </ThemeShell.theme_shell>
    """
  end

  defp theme_id do
    {:ok, id} = Catalog.key_to_id(:aurora)
    id
  end
end
```

Notes on the real pattern (matching Quill and Rhythm):
- `ThemeShell.chrome/1` renders the language switcher (`TymeslotWeb.Components.LanguageSwitcher`),
  which takes no theme argument: it emits the theme-neutral classes `lang-switcher`,
  `lang-switcher__button`, `__panel`, `__item` and `__item--active`, which the theme's
  own CSS styles. Your wrapper only names the class of its container (`language_class`).
- `theme_tokens` arrives as an assign; `ThemeShell.theme_shell/1` renders it with
  `ThemeStyle.theme_style/1`. Never write your own `<style>` block for customisation values.
- `organizer_user_id` is an **integer**.
- `ThemeShell.extensions/1` renders the theme extensions (`Layouts.render_theme_extensions/1`)
  wherever you place it, handing them `theme_id`, `organizer_user_id`,
  `should_show_branding`, and `demo_mode` when the page assigned one. Do not hand-roll
  a "Powered by Tymeslot" footer. A branding banner configured as an extension is
  designed for a footer row below the content (Quill's and Rhythm's grid,
  `grid-template-rows: 1fr auto`, gives it the second row); a theme with another layout
  checks the banner stays within the viewport on a content-fitting page.
- Pass `demo_mode` on with `{Map.take(assigns, [:demo_mode])}` rather than as
  `demo_mode={@demo_mode}`, so the extensions see it only when the page set it.
- `ThemeShell.style_attrs/1` spreads an inline style, or no attribute at all for `nil`.
- `LegalLinks.footer/1` is the organiser's legal notice and privacy policy links, the
  last row of the page grid, after the extensions and never inside a `show_extensions`
  guard. `legal_links` is required, so the compiler names any page that forgets to pass
  it; a preview with no organiser passes `legal_links={nil}`.

#### 4. **Step Components**

Each step is a separate LiveComponent:

```elixir
defmodule TymeslotWeb.Themes.Aurora.Scheduling.Components.OverviewComponent do
  use TymeslotWeb, :live_component

  alias Tymeslot.MeetingTypes
  alias TymeslotWeb.Themes.Shared.StepEvents

  @impl Phoenix.LiveComponent
  defdelegate update(assigns, socket), to: StepEvents

  @impl Phoenix.LiveComponent
  defdelegate handle_event(event, params, socket), to: StepEvents

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div class="overview-step">
      <h1>Select Meeting Duration</h1>
      <div class="meeting-types">
        <%= for mt <- @meeting_types do %>
          <% slug = MeetingTypes.effective_slug(mt) %>
          <button
            type="button"
            phx-click="choose_duration"
            phx-value-duration={slug}
            phx-target={@myself}
            data-testid="duration-option"
            data-duration={slug}
            data-fact="meeting_type"
            data-value={slug}
            aria-current={if @selected_duration == slug, do: "true"}
          >
            {mt.name}
          </button>
        <% end %>
      </div>
    </div>
    """
  end
end
```

Choosing a meeting type is the way on; a theme that wants a separate Next sends `select_duration` instead and renders one. A choice that navigates is not a toggle: mark the chosen one `aria-current="true"` (no attribute on the others), reserving `aria-pressed` for a control that stays put.

**What a step may read.** Each step component receives the scheduling LiveView's assigns (`SchedulingPage` passes them through, `StepEvents.update/2` copies them in). A step relies only on those below; every other assign the LiveView holds belongs to the flow and may change. "mount" means the page holds the assign from the moment it mounts, possibly as a default (`nil`, `[]`, `""`) until the step that fills it; read an "optional" one as `assigns[:name]`. An assign a theme sets itself (in `handle_theme_event/3`) is absent until then, so it is read as `assigns[:name]` too. `step_assigns_doc_test.exs` holds every "mount" row to the mounted page of every registered theme.

<!-- step-assigns:start -->
| Assign | Read on | Present | Holds |
|---|---|---|---|
| `locale` | every step | mount | the page's locale (`data-locale`, date and time formatting) |
| `current_state` | every step | mount | the step on screen (`:overview`, `:length`, `:schedule`, `:series`, `:questions`, `:booking`, `:confirmation`) |
| `theme_tokens` | every step | mount | the `%Tokens{}` of the organiser's customisation; templates render from its `media` |
| `organizer_profile` | overview, schedule, booking, confirmation, awaiting payment | mount | the organiser's profile: name, avatar, greeting, `headline`, `bio` |
| `username_context` | every step | mount | the organiser's username, for paths |
| `legal_links` | every step, and every other public page | mount | `Profiles.public_legal_links/1`: `%{legal_notice_url:, privacy_policy_url:}`, each a string or `nil`; pass `BookingForm.privacy_policy_url(assigns[:legal_links])` as `privacy_policy_url` to `BookingForm.booking_form/1` for the privacy notice |
| `meeting_types` | overview | mount | the organiser's active meeting types |
| `host_currency` | overview, length, schedule, booking | mount | the currency the organiser's paid meeting types are priced in, for `BookingText.price_label/3`; `nil` while none is paid |
| `selected_duration` | overview, schedule, booking | mount | the chosen meeting type's duration slug; `nil` until one is chosen |
| `duration` | schedule, questions, booking, confirmation | mount | the duration slug the schedule step was entered with (`"30-minutes"`), `nil` before; never print it: show the length with `BookingText.duration_label/1`, or take the number from `ChosenLength.slot_minutes(assigns)` |
| `meeting_type` | schedule, booking, confirmation | mount | the chosen meeting type; `nil` until a step resolves one |
| `user_timezone` | schedule, booking, confirmation | mount | the booker's timezone |
| `timezone_dropdown_open` | schedule | mount | whether the timezone picker is open |
| `timezone_search` | schedule | mount | the timezone picker's search text |
| `week_start` | schedule | mount | `:monday` or `:sunday`, the day the calendar's weeks start on: the visitor's, else the organiser's; pass it to `MonthCalendar` as `first_day` and to `LocalizationHelpers.weekday_headings/1` |
| `current_week_start` | schedule | mount | the first day of the week on screen, on `:week_start` |
| `current_month` | schedule | mount | the month on screen (month calendar) |
| `current_year` | schedule | mount | the year on screen (month calendar) |
| `calendar_today` | schedule | mount | today, in the booker's timezone |
| `calendar_landing` | schedule | mount | where the calendar opens (`CalendarHelpers.landing_week/1`) |
| `month_availability_map` | schedule | mount | which days of the month have a slot; `:loading` or `nil` until fetched |
| `availability_status` | schedule | mount | the month fetch's state (`:not_loaded`, `:loading`, `:error`, ...) |
| `month_availability_error` | schedule | mount | why the month could not be fetched |
| `booking_window_days` | schedule | mount | how many days ahead the organiser takes bookings |
| `selected_date` | schedule, booking, confirmation | mount | the day the booker chose |
| `selected_time` | schedule, booking, confirmation | mount | the time the booker chose |
| `available_slots` | schedule | mount | the chosen day's slots |
| `loading_slots` | schedule | mount | whether the day's slots are loading |
| `calendar_error` | schedule | mount | why the day's slots could not be fetched |
| `slot_interval_minutes` | schedule | mount | the interval of the slots on screen |
| `duration_minutes` | schedule | mount | the meeting length the slots are for |
| `expanded_hour` | schedule | mount | the hour group open in the slot list |
| `entered_via_overview` | schedule | mount | whether the booker came from the overview (shows Back) |
| `week_slots` | schedule | mount | the week of slots, `nil` until the step sends `load_week` (see [A week of slots](#a-week-of-slots)) |
| `week_slots_loading` | schedule | mount | whether the week is loading |
| `week_slots_error` | schedule | mount | why the week could not be fetched |
| `series_choice` | series, booking | mount | the series chosen (`Journey.Facts.Series`): `nil`, `:single`, or `%{mode:, starts:, count:}`; `Series.count/1` gives the sessions booked, nil for a single session |
| `series_preview` | series | mount | the sessions the last check judged; render `Series.rows/1` (each row's `status`: `:available`, `{:unavailable, reason}` or `:pending`) and `SeriesParts.occurrence_list/1` rather than reading it |
| `series_checking?` | series | mount | whether a check of the series is in flight |
| `series_error` | series | mount | why the last check gave no answer (`:availability_unverifiable`, `:overlapping_starts`, `:invalid_count`), else nil; `SeriesParts.check_error/1` words it |
| `series_refocus` | series | mount | whether the moment takes the focus back to where sessions are added, set once one was added; pass it to `SeriesParts.refocus/1` on the control that mounts there |
| `series_picker` | series | mount | a flexible series' picker of further sessions, nil while closed; `SeriesPicker.days/1` lists what it offers |
| `series_offered?` | series | mount | whether the meeting type's series is offered, settled once per type |
| `series_single_allowed?` | series | mount | whether the booker may book just the time picked |
| `series` | confirmation | mount | the series a submission booked, nil for a single booking (every submission starts without one) |
| `series_meetings` | confirmation | mount | the sessions a series booking made, in order; `[]` for a single booking |
| `engine` | questions | mount | the custom-questions engine; `CustomQuestions.Events.assign_render_state/1` derives the question on screen from it |
| `form` | booking | mount | the booking form |
| `validation_errors` | booking | mount | the booking form's visible errors |
| `submitting` | booking | mount | whether the booking is being submitted |
| `is_rescheduling` | length, schedule, booking, confirmation | mount | whether this booking replaces an earlier one |
| `guest_emails` | booking, confirmation | mount | the guests added, on a meeting type asking for their addresses |
| `guest_count` | booking, confirmation | mount | how many guests come with the booker, on a meeting type asking for a number only; the confirmation words either through `GuestBooking.summary/1` |
| `guests_open` | booking | mount | whether the guest field is open |
| `guest_input` | booking | mount | the guest address being typed |
| `guest_error` | booking | mount | why a guest address, or one more person, was refused |
| `max_guests` | booking | mount | how many guests the meeting type allows |
| `location_options` | booking | mount | the meeting type's locations |
| `location_video_choices` | booking | mount | the video providers per location |
| `selected_location_id` | booking | mount | the chosen location |
| `selected_video_id` | booking | mount | the chosen video provider |
| `selected_venue_id` | booking | optional | the chosen venue of an in-person location offering several |
| `location_phone` | booking | mount | the phone number typed for a phone location |
| `location_error` | booking | mount | why the location answer was refused |
| `name` | confirmation | mount | the booker's name (from the confirmation route) |
| `email` | confirmation | mount | the address the confirmation went to |
| `meeting_uid` | confirmation | mount | the booked meeting's id (for the calendar links); nil for a seat on a group meeting, whose uid names the shared slot |
| `seat_token` | confirmation | mount | a group seat's management token, under which the confirmation's calendar links take the seat's own entry instead (`PathHandlers.calendar_ics_path/1`, `google_calendar_path/1`) |
| `paid_price` | confirmation | optional | what a paid booking's payment took, written for the guest's locale, set when an embedded booker's payment lands (`MeetingPrice.paid_price/2`); `nil` otherwise |
| `planned_sessions` | schedule | optional | a fixed-date meeting type's upcoming sessions, or every date of a package (`SessionList.load/3`), set with each availability fetch, `nil` for any other type: pass it to `SessionList.session_list/1` as `sessions`, and show the calendar only when `SessionList.show_calendar?/1` holds |
| `reschedule_seat_from` | schedule | mount | on a seat move, the start of the group spot being moved (`GroupSession.seat_move_notice/1`), else nil |
| `owner_preview` | confirmation | mount | whether the organiser is previewing their own page |
| `custom_fields_snapshot` | confirmation | mount | the custom questions as they were when booked |
| `awaiting_payment_checkout_url` | awaiting payment | optional | the Stripe Checkout address an embedded paid booking opened in a new tab, set as the page enters the wait, and `nil` on a wait found again after a reconnect; a theme's own `awaiting_payment:` outcome hands it to `AwaitingPayment.awaiting_payment/1` |
| `custom_field_answers` | confirmation | mount | the booker's answers |
| `meeting_status` | confirmation | optional | the booked meeting's status, set once a booking is submitted |
| `verification_deadline_at` | confirmation | optional | when the hold on a booking awaiting its attendee's email confirmation runs out (a UTC `DateTime`), set once a booking is submitted, nil for any other booking; `ConfirmationText.check_inbox_message/2` states it on the attendee's clock |
| `booker_may_change` | confirmation | optional | whether the booker may cancel or move the booking themselves, set once a booking is made; `false` when its meeting type leaves changes to the host, and `ConfirmationText.change_note?/1` then drops the note about the links in the email |
| `verification_resend` | confirmation | optional | the outcome of the last "Resend email" press while the booking waits for its attendee to confirm their email (`VerificationNotice.resend/1`'s `state`), nil before any |
| `embedded` | every moment | optional | `true` when the page is served inside a signed embed (`EmbedAuthHook`), unset otherwise; a field there takes no `autofocus`, which the browser refuses inside a cross-origin frame with a console error |
| `journey_focus` | every moment | optional | the moment that has just become current through the visitor's own action (a choice that opened it, Next, Back, the step indicator, an Edit), whose `Journey.Components.moment_heading/1` then takes the focus; unset on page load and after a reconnect |
<!-- step-assigns:end -->

A moment's component also receives `moment`, its key, and `moment_state`, how it stands (`:current`, `:done` or `:open`; always `:current` under `Navigators.Paged`), from `SchedulingPage`, and its events are relayed under `moment` (`StepEvents.moment/1`). An outcome's component receives neither. They are the component's assigns, not the LiveView's, so the table does not list them.

The wrapper's assigns are listed under [Theme Template Rendering](#theme-template-rendering).

#### 5. **Shared Modules**

Leverage the shared modules rather than duplicating them: the table under [Shared Modules You'll Use](#shared-modules-youll-use) lists each, and [Shared Components](#shared-components) the components a step renders.

#### 6. **Event Communication Pattern**

Templates send one of the canonical events (listed in `Shared.StepEvents`'s moduledoc) with `phx-target={@myself}`; an overview whose meeting type is the way on sends `choose_duration` (`phx-value-duration` the type's slug), which the relay passes on as `select_duration`, then `next_step`; the component delegates `handle_event/3` to `Shared.StepEvents`, which relays `{:step_event, moment, event, data}` to the LiveView, where `Journey.Runtime.handle_step_event/4` routes it to the fact that owns it. A theme never writes its own relay. For an event of its own, a template sends `phx-click="theme:<name>"` (with `phx-target={@myself}`); the relay forwards it untouched and the macro calls your `handle_theme_event(name, params, socket)` with the prefix stripped, from whichever step sent it (`socket.assigns.current_state` says which). The prefix cannot take over a canonical event: `theme:next_step` reaches your hook as `"next_step"` and moves nothing. An unprefixed step event the engine does not take is dropped with a warning (theme id, step, event; once per name and page view), on every step. Any visitor can send `theme:<anything>`, so an override of the hook replaces its default wholesale and must end with a catch-all clause, or an unknown name raises. Make it `defp handle_theme_event(event, params, socket), do: super(event, params, socket)`: the default logs the name with the same warning and returns `{:noreply, socket}` (the fixture theme's `live.ex` shows the pattern).

### Theme Template Rendering

You do not write `render/1`: `use SchedulingLive, wrapper:, steps:` (or
`journey:`) generates it through `Shared.SchedulingPage`. Your wrapper
receives `theme_tokens`, `locale`, `language_dropdown_open`,
`current_state`, `organizer_user_id`, `owner_preview`,
`should_show_branding` (which may be absent), `demo_mode` when the LiveView
assigned one, and an inner block; `steps:` must name a LiveComponent for
each of `:overview`, `:schedule`, `:questions`, `:booking` and
`:confirmation`, and no other key, and a `journey:` must pass
`Journey.build!/2`; compilation checks both.

### The markup contract

Whatever a theme's markup, the element that sets a fact carries `data-fact`, and the control that moves the visitor on carries `data-intent`. `TymeslotWeb.BookingDriver` (`test/support/booking_driver.ex`, with the page-reading helpers it splits out into `TymeslotWeb.BookingDriver.Page`, `test/support/booking_driver/page.ex`) finds a booking page's controls by these attributes alone (on a page that moves on by itself, `continue/1` also reads the `data-moment` and `data-moment-state` that `BookingDriver.Page.moments/1` collects, to see whether another moment has opened), so the shared flow suites book on a new theme without a driver of its own, and `test/tymeslot_web/themes/markup_contract_test.exs` holds every registered theme to them: each moment, while it is on screen, marks every fact it collects that the booking needs. The shared components render their rows already; a theme renders the rest.

The one decision the driver does not take from the markup is whether a meeting type is already chosen or defaulted: `BookingDriver.choose_meeting_type/2` reads `assigns[:selected_duration]` for that, because the markup does not say. Every other choice reads the attributes below; assigns serve only the driver's waits.

| Attribute | On | Value | Provided by |
|---|---|---|---|
| `data-fact="meeting_type"` | each meeting-type choice | `data-value`: what `select_duration` sends, the type's slug (`MeetingTypes.effective_slug/1`) | theme |
| `data-fact="length"` | each length choice of a meeting type offering several | `data-value`: what `select_length` sends, the length in minutes | theme |
| `data-fact="series"` | each control that changes the series: the count stepper's buttons, a flexible picker's times | `data-value`: what it sends (the count, or the session's start in ISO 8601) | theme; shared on `SeriesParts.picker_slots/1` |
| `data-fact="date"` | each day button of a picker of days | `data-value`: the ISO date | theme |
| `data-fact="time"` | each time button | `data-value`: what `select_time` sends | shared (`SlotList`) |
| `data-fact="slot"` | each button that picks a day and a time in one click | `data-date` (ISO) and `data-time` | shared (`WeekGrid`) |
| `data-fact="answer"` | the `<form>` of a question typed into (text-like questions, a long single select), or each choice of a question answered by a click (option cards, yes/no, the acknowledgement) | `data-question`: the question id; a choice also `data-value`, what it sends | shared (custom-question inputs) |
| `data-fact="attendee"` | the booking `<form>` | none | shared (`BookingForm`) |
| `data-intent="continue"`, `data-intent="back"` | the controls that move to the next and to the previous moment (`next_step`, `back_step`) | none | theme |
| `data-intent="submit"` | the button that submits the booking form | none | theme |
| `data-intent="restart"` | the outcome's fresh start (`schedule_another`) | none | theme |
| `data-intent="earlier"`, `data-intent="later"` | the arrows that move a picker of days or slots to the previous and the next period | none | theme; shared on `WeekGrid` |
| `data-alternate` | every mark on a copy of a choice, or of its arrows, rendered for another screen size than the desktop one | none | theme |

The rules:

- **One control per value, plus alternates.** A page that renders the same choice twice for different screen sizes (Quill's week strip for narrow screens beside its month grid) marks both copies and their arrows, so a browser on any screen finds the controls it shows, and adds `data-alternate` to every mark on the copy a desktop visitor does not see. A reader that cannot tell what is visible (`BookingDriver`, the LiveView suites) skips `[data-alternate]` and works the other copy, which is then the only one per value. A padded day of the neighbouring month belongs to another period and carries no `data-fact`, so the days marked are exactly the period on show; that is how the driver knows whether a date lies earlier or later. `markup_contract_test.exs` fails on two day buttons with one value outside the alternates.
- **For finding, never for styling.** No stylesheet or script selects these attributes, so adding them changes no pixel; style the classes, as before.
- **The test ids stay.** The e2e suites and the visual harness still read the `data-testid`s below.
- **Not every control is a fact.** `TimezonePicker`, `GuestField` and `LocationField` carry none: the timezone is accepted on every moment, and guests and the location belong to the attendee. A by-hour toggle in `SlotList` opens a drawer and sets nothing.

A theme's own picker that loads its data from a `phx-mounted` binding (as `WeekGrid` sends `load_week`) needs nothing more: `BookingDriver.load/1` sends a page's `phx-mounted` pushes as a browser does on mount.

### Markup the shared tests rely on

The shared test suites, their helpers, the end-to-end suites and the visual harness find elements on a booking page by markup, not by what a theme calls things. A theme that does not render a hook below fails them, usually with "element not found". A theme that builds its steps from the shared components (`SlotList`, `WeekGrid`, `TimezonePicker`, `BookingForm`, `GuestField`, `LocationField`, `ApprovalNotice`, `CustomAnswers`, `ThemeShell`, and `MeetingPageBodies` through `Shared.DefaultPages`) gets most of these for free; the tables mark each hook "shared" (the component renders it, you keep it) or "theme" (you render it).

The readers are: `TymeslotWeb.BookingDriver` (`test/support/booking_driver.ex`, with `TymeslotWeb.BookingDriver.Page`, `test/support/booking_driver/page.ex`; they read only the attributes of §"The markup contract", bar the one `assigns[:selected_duration]` read of `choose_meeting_type/2` and, on a page that moves on by itself, the `data-moment` and `data-moment-state` that `continue/1` reads through `Page.moments/1`) and `booking_test_helpers.ex`, `markup_contract_test.exs`, the suites that loop over `ThemeTestMatrix.registered/0` or `all/0` (`theme_booking_flow_test.exs`, `theme_booking_step_parity_test.exs`, `theme_approval_disclosure_test.exs`, `booking_accessibility_test.exs`, `guest_booking_flow_test.exs`, `custom_fields_booking_flow_test.exs`, `reschedule_entry_test.exs`, `linked_date_test.exs`, `visitor_today_test.exs`, `timezone_change_selection_test.exs`, `booker_hook_classes_test.exs`, `ignored_step_event_test.exs`, the meeting and readiness suites), the e2e suite `embed_sizes_matrix_test.exs`, and the visual harness (`SEL` and `MASKS` in `capture.mjs`). Quote a hook exactly: the tests use `data-testid` for what is stable and a class or event name only where it is listed here. A theme also has an entry in `ThemeTestMatrix` (`wrapper_class`, `schedule_view`, `selected_duration_selector`, `video_background`, `pins_schedule_actions`), and the suites read those fields instead of a hard-coded name.

#### Whole page

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| The `wrapper_class` of the `ThemeTestMatrix` entry (for example `quill-theme-wrapper`) | the outermost element of every page the theme draws: the booking page, the readiness notice, the cancel and reschedule pages | theme (`class` on `ThemeShell.theme_shell/1`) | dispatcher, readiness, ignored-event and meeting-management suites |
| `[data-booker-root]` | the theme's outermost element, once | shared (`ThemeShell.theme_shell/1`) | `booker_hook_classes_test.exs`, `shared/embed.css` |
| `.booker-page` | a page grid of the theme's own, if it has one | theme (Quill and Rhythm) | the theme's own `iframe.css`, `shared/background-motion.css` |
| `.booker-card` | every card on a step and on the meeting, poll and payment pages | theme | `booker_hook_classes_test.exs` (on the overview), `shared/embed.css` |
| `[data-phx-component]` | the root of each step: a step is a LiveComponent, and its events are sent to it (`with_target`) | theme (a `steps:` component) | `ignored_step_event_test.exs` (`[data-phx-component]:has([data-testid='duration-option'])`), `BookingDriver.load/1` (the component a `phx-mounted` push targets) |
| `[data-testid="readiness-notice"]` | the notice shown instead of the flow when the organiser has no calendar | shared (`SchedulingPage`, `ErrorComponent`) | `no_calendar_readiness_test.exs`, `poll_voting_mount_test.exs` |
| `[data-testid="preview-notice"]` | the owner-preview banner | shared (`ThemeShell.chrome/1`) | `owner_preview_booking_test.exs` |
| `.lang-switcher button[phx-click="toggle_language_dropdown"]` and `button[phx-click="change_locale"][phx-value-locale]` | the language switcher | shared (`ThemeShell.chrome/1`) | `embed_primary_colour_test.exs` |
| The configured theme extensions (an element with the id the extension chooses, `data-theme-id` set from `theme_id`) | where the theme places `ThemeShell.extensions/1` (a footer row in Quill and Rhythm) | shared (`ThemeShell.extensions/1`) | `layout_extension_test.exs`, the e2e branding-footer check |
| `[data-testid="legal-links"]` (a `<footer>` holding an `<a>` per link set, legal notice first, each `target="_blank" rel="noopener noreferrer"`) | the last row of the page grid, after the extensions, on every page the wrapper draws, payment pages included; absent when neither link is set | shared (`LegalLinks.footer/1`), placed by the theme | `legal_links_footer_test.exs`, `profile_legal_links_form_test.exs` |
| `[data-testid="<theme key>-<page>"]` (`cancel`, `cancel-confirmed`, `reschedule`, `payment-processing`, `payment-cancelled`) | the body of each meeting and payment page, once | shared for a theme with a `page_shell:` (`DefaultPages`), the theme's own page modules otherwise | `legal_links_footer_test.exs`, the payment return suite |
| `[data-phx-main].phx-connected` | the LiveView root, once connected | Phoenix | e2e suites, visual harness |
| `#background-motion-toggle` (`phx-hook="BackgroundMotionToggle"`, `aria-label`, `data-label-pause`, `data-label-play`) next to a `<video>` | the page, only when the theme's `video_background` is true | shared (`<.background_motion_toggle />`); you render the `<video>` | `booking_accessibility_test.exs`, the `BackgroundMotionToggle` hook |
| `[data-visual-mask]`, `.timezone-time-display`, `.timezone-offset-badge` | text that changes between runs (the visitor's local clock, today's UTC offset) | theme (optional) | visual harness `MASKS`; a theme can add its own in its harness module's `masks` |

#### Overview step

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `[data-testid="duration-option"]` | a `<button>` per meeting type, with `phx-click="choose_duration"` (or `select_duration` where a theme keeps a Next of its own), `phx-value-duration` and `data-duration` both the meeting type's slug (`MeetingTypes.effective_slug/1`) and `phx-target={@myself}`; on a pinned reschedule the pinned card shows chosen, and choosing it moves on with that type | theme | parity and reschedule suites, e2e, visual harness (`[data-duration="<slug>"]`); `BookingDriver` reads its `data-fact="meeting_type"` |
| The `selected_duration_selector` of the `ThemeTestMatrix` entry | matches the card only while it is selected (Quill marks the button with `.duration-card--selected`, Rhythm its wrapper with `.selected`) | theme (you choose the marker and register the selector) | `reschedule_entry_test.exs` |
| `[data-testid="next-step"]` | only an overview that keeps a Next of its own (no shipped theme does: the meeting type is the way on): a `<button>` with `phx-click="next_step"` and `phx-target={@myself}`, `disabled` until a duration is chosen | theme | parity and reschedule suites, e2e, visual harness; `BookingDriver` reads its `data-intent="continue"` |
| `id="<moment>-step"`, `data-moment`, `data-moment-state` | the root of every moment's component, the classic steps' included | theme (`SchedulingPage` gives the component `moment` and `moment_state`) | `BookingDriver.continue/1`, which tells a page that moved on by itself through them |
| `[data-testid="approval-pill"]` | inside the duration card of a meeting type that needs approval (`Approval.required?/1`) | shared (`ApprovalNotice.pill/1`), placed by the theme | `theme_approval_disclosure_test.exs` |

#### Schedule step: calendar view

A theme whose `schedule_view` is `:calendar` (days, then the chosen day's times).

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `[data-testid="calendar-day"]` | a `<button>` per day with `data-date` (ISO date), `phx-click="select_date"`, `phx-value-date`, `phx-target`; `disabled` while the day has no times, is outside the month on show, or availability is loading; `aria-current="date"` on today in the visitor's timezone; `aria-pressed` on every day, `"true"` on the chosen one, which is what the suites read (the class `selected` or `calendar-day--selected` is the theme's styling); the days of the period on show also carry `data-fact="date"` and `data-value`, one copy per day besides any marked `data-alternate` (§"The markup contract") | theme | `linked_date_test.exs`, `timezone_change_selection_test.exs`, e2e, visual harness, and `AutoScrollToSlots` (moves focus on from a button matching `[data-testid="calendar-day"]` or `.week-day-cell`); `BookingDriver` reads its `data-fact="date"`; `visitor_today_test.exs` does not read the testid but the button itself (`button[phx-click='select_date'][aria-current='date']`) |
| `.calendar-day--loading` (or `.loading` on a `.week-day-cell`) | a day button while its availability is loading | theme | visual harness waits for it to clear |
| `.calendar-day--other-month` | a padded day of the neighbouring month, if the grid pads | theme (optional) | visual harness (`SEL.day` ignores it) |
| `button.calendar-nav-button` | each calendar navigation button, with `phx-click` `prev_month`, `next_month`, `prev_week` or `next_week`, `disabled` at the edge of the booking window | theme | `BookingTestHelpers.show_month/3` (`button[phx-click="next_month"]`, `prev_month`), visual harness (`[phx-click^="next"]`); `BookingDriver` reads the marked arrows' `data-intent="earlier"` and `"later"` |
| `.calendar-month-label` | on a month-paged calendar (one with a `next_month` button): the month and year, as `LocalizationHelpers.get_month_year_display/2` writes them | theme | `BookingTestHelpers.showing_month?/2` and `show_month/3` |
| `[data-testid="schedule-actions"]` | the row that holds Back and Next | theme | `embed_sizes_matrix_test.exs` (overlap, reachability and pinning checks) |
| `[data-testid="next-step"]` | a `<button>` with `phx-click="next_step"`, `disabled` until a date and a time are chosen | theme | e2e, visual harness; `BookingDriver` reads its `data-intent="continue"` |
| `[data-testid="back-step"]` | a `<button>` with `phx-click="back_step"`, only when `@entered_via_overview` | theme | e2e, `custom_fields_booking_flow_test.exs`, visual harness |
| `#slots-container.slot-list` (`phx-hook="AutoScrollToSlots"`), `.slot-list__heading` (`tabindex="-1"`), `[data-slots-loaded]` (the chosen date) | the time list; the hook scrolls to it and focuses the heading once times load | shared (`SlotList`) | `AutoScrollToSlots`, `slot_list_test.exs` |
| `[data-testid="time-slot"]` | a `<button>` per time with `data-time`, `phx-value-time`, `phx-click="select_time"` | shared (`SlotList`) | timezone, reschedule and e2e suites, visual harness; `BookingDriver` reads its `data-fact="time"` |
| `[data-testid="slot-hour"]` | the hour button of a by-hour list (`phx-value-hour`, `aria-expanded`) | shared (`SlotList`) | `SlotPickerTestHelpers.rendered_hours/1`, visual harness |
| `button.tz-picker__trigger`, `.tz-picker__search` | the timezone trigger (accessible name contains its visible text, announces its dialog) and the search box | shared (`TimezonePicker`) | `booking_accessibility_test.exs` |

#### Schedule step: week-grid view

A theme whose `schedule_view` is `:week_grid` renders the shared `WeekGrid` instead of the calendar and the time list, so it has no `calendar-day` or `time-slot` buttons.

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `[data-testid="week-grid"]` | the grid, inside the schedule step's LiveComponent (`target={@myself}`), so `load_week` reaches it | shared (`WeekGrid`) | `BookingDriver.load/1`, which sends its `phx-mounted` `load_week` as a browser would |
| `[data-testid="week-slot"]` | a `<button>` per free time with `data-date`, `data-time`, `phx-click="select_slot"`, `disabled` while the week loads | shared (`WeekGrid`) | `custom_fields_booking_flow_test.exs`; `BookingDriver` reads its `data-fact="slot"` |
| `[data-testid="week-grid-prev"]`, `[data-testid="week-grid-next"]` | the week buttons (`prev_week`, `next_week`) | shared (`WeekGrid`) | `week_slots_flow_test.exs`; `BookingDriver` reads their `data-intent="earlier"` and `"later"` |
| `.week-grid__nav` | the navigation row | shared (`WeekGrid`) | `embed_sizes_matrix_test.exs` (overlap check) |
| `[data-testid="schedule-actions"]`, `[data-testid="next-step"]`, `[data-testid="back-step"]` | as in the calendar view | theme | e2e; `BookingDriver` reads the `data-intent`s |
| `button.tz-picker__trigger`, `.tz-picker__search` | as in the calendar view | shared (`TimezonePicker`) | `booking_accessibility_test.exs` |

The visual harness has no selector for the grid: a theme that uses it supplies `openSchedule` and `pickSlot` in its harness module.

#### Questions step

The step appears only when the meeting type has custom questions. The engine renders the inputs; the theme renders the navigation.

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `button[phx-click="next_step"][phx-target]` and `button[phx-click="back_step"][phx-target]` | one of each on screen, so a test's selector is unambiguous | theme | `custom_fields_booking_flow_test.exs`, `long_single_select_flow_test.exs`, visual harness (`next` or `next_step`); `BookingDriver` reads their `data-intent="continue"` and `"back"` |
| `form[id^="cq-form-"]` (`phx-submit="next_step"`), `input[name="value"]`, `select[name="value"]` | a text-like question and a long single select | shared (custom-questions inputs) | `long_single_select_flow_test.exs`, `custom_fields_booking_flow_test.exs`, visual harness |
| `label.custom-question-option-card`, `label.custom-question-yes-no-tile` (`.is-yes`, `.is-no`, inside `.custom-question-yes-no`), `input[type="checkbox"][phx-value-choice]` | the option, yes/no and acknowledgement inputs | shared (custom-questions inputs) | `custom_fields_booking_flow_test.exs`, `embed_sizes_matrix_test.exs`, visual harness |

#### Booking step

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `form[data-testid="booking-form"]` (`id="booking-form"`, `novalidate`, `phx-submit="submit"`) | the booking form | shared (`BookingForm`) | e2e, visual harness, parity and custom-field suites; `BookingDriver` reads its `data-fact="attendee"` |
| `[name="booking[name]"]`, `[name="booking[email]"]`, `[name="booking[message]"]` (`input#booking-form_name` and `input#booking-form_email` `required`; a `<span class="text-red-500">` in `label[for="booking-form_name"]` and `label[for="booking-form_email"]`; `.input-error` on an invalid field) | the form's fields | shared (`BookingForm`, the core `input`) | `BookingDriver.fill_attendee/2` and `submit/2`, parity suite, visual harness, e2e |
| `booking[feedback]` (honeypot), then the bot check: render `SecurityFields.captcha_field/1` and `captcha_notice/1` inside the form and spread `captcha_form_attrs/3` on the form. Under reCAPTCHA that is `booking[g-recaptcha-response]`, `.recaptcha-notice` and `phx-hook="RecaptchaV3"` on the form; under ALTCHA, `div#booking-altcha.altcha-field[phx-hook="Altcha"][phx-update="ignore"]` holding `altcha-widget[name="booking[altcha]"]` | the anti-spam fields | shared (`BookingForm`) | `theme_booking_step_parity_test.exs`, `booking_form_test.exs` |
| `.booking-privacy-notice`, `data-testid="booking-privacy-notice"` (only when the organiser has a privacy policy) | the sentence naming who receives the guest's details, with a link to the policy | shared (`BookingForm`) | `legal_links_footer_test.exs` |
| `[data-testid="submit-booking"]` | a `<button type="submit" form="booking-form">`, `disabled` until the form is valid and while submitting; its label comes from `BookingLabels.submit_label/3` (it must read "Request meeting", not "Book Meeting", when approval is required) | theme | approval suite, visual harness; it carries `data-intent="submit"` |
| `[data-testid="back-step"]` | a `<button>` with `phx-click="back_step"` | theme | `custom_fields_booking_flow_test.exs`, e2e, visual harness |
| `[data-testid="guest-toggle"]`, `guest-input`, `guest-add`, `guest-chip`, `guest-close` (and `form.guest-add` with `novalidate`) | the guest field, inside the form's block | shared (`GuestField`) | `guest_booking_flow_test.exs`, visual harness |
| `[data-testid="guest-count-fewer"]`, `guest-count-more`, `guest-count-people` | the same field on a meeting type that asks how many people are coming | shared (`GuestField`) | `guest_count_flow_test.exs` |
| `[data-testid="location-field"]`, `location-option`, `location-error`, `video-provider-field`, `video-provider-option` (`data-video-integration-id`) | the location choice, when the meeting type offers one | shared (`LocationField`) | `location_choice_flow_test.exs`, visual harness |
| `[data-testid="approval-notice"]` | a block above the submit button, when the meeting type needs approval | shared (`ApprovalNotice.block/1`), placed by the theme | `theme_approval_disclosure_test.exs` |
| `[data-testid="verification-notice"]` | a line directly after the approval notice, when the meeting type requires the attendee to confirm their email | shared (`VerificationNotice.line/1`), placed by the theme | `verification_preview_test.exs` |

#### Confirmation step

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `[data-testid="confirmation-heading"]` | the heading shown once the booking is made (and not shown while a preview or a failed booking blocks it) | theme | booking flow and guest suites, visual harness |
| `[data-testid="add-to-calendar"]` | an `<a>` to `PathHandlers.calendar_ics_path/1`, rendered only when a `meeting_uid` (or a group seat's `seat_token`) is known and `ConfirmationText.follow_ups?/1` holds | theme | `custom_fields_booking_flow_test.exs`, visual harness (`confirmationCta`) |
| `[data-testid="add-to-google-calendar"]` | an `<a>` to `PathHandlers.google_calendar_path/1` with `target="_blank" rel="noopener noreferrer"` (Google's form will not load in an embed's iframe), beside the calendar file's link and under the same conditions; the path is nil for a request awaiting approval | theme | `google_calendar_booking_journey_test.exs` |
| `[data-testid="schedule-another"]` | a `<button>` with `phx-click="schedule_another"` | theme | `reschedule_completion_test.exs`, visual harness (`confirmationCta`); `BookingDriver.book/2` waits for its `data-intent="restart"` |
| `.custom-answers`, `.custom-answers__value` | the booker's answers | shared (`CustomAnswers`) | `long_single_select_flow_test.exs` |
| `[data-testid="approval-notice"]` | when the booking awaits approval (`ApprovalDisplay.awaiting_approval?/1`) | shared (`ApprovalNotice.block/1`), placed by the theme | `theme_approval_disclosure_test.exs` |
| `[data-testid="check-inbox"]` | the message under the heading while the booking waits for its attendee to confirm their email (`ConfirmationText.status/1` is `:check_inbox`), reading `ConfirmationText.check_inbox_message/2`; the reschedule or withdraw hints are left out then | theme | `confirmation_verification_test.exs`, `verification_preview_test.exs` |
| `[data-testid="resend-verification"]` | the "Resend email" button beside that message, `phx-click="resend_verification_email"` to the LiveView (`Shared.VerificationResend`) | shared (`VerificationNotice.resend/1`), placed by the theme | `verification_preview_test.exs` |
| `[data-testid="awaiting-payment"]` (`#awaiting-payment`, `phx-hook="PaymentRedirectOpenTab"`) | the placeholder for a paid embedded booking | shared (`SchedulingPage`, `AwaitingPayment`) | visual harness |

#### Journey moments

| Hook | Where | Who |
|---|---|---|
| `id="<moment>-step"`, `data-moment`, `data-moment-state` (`current`, `done`, `open`) | each moment's root | theme |
| `data-intent="edit"` with `phx-value-step="<moment>"`, sending `navigate_to_step` to the LiveView | an answered moment's Edit (`Navigators.Transcript`) | theme; `BookingDriver.edit/2` presses it |
| `ol.journey--transcript`, `div.journey--continuous` | around the moments | shared (`Journey.Components.frame/1`) |
| `#<moment>-heading-<state>` with `phx-mounted` focus | the moment's heading | shared (`Journey.Components.moment_heading/1`) |

#### Meeting, poll and payment pages

A theme with a `page_shell:` gets all of these from the shared bodies. A theme with its own pages renders them itself.

| Hook | Must be on | Provided by | Read by |
|---|---|---|---|
| `[data-testid="cancel-meeting"]` and `[data-testid="keep-meeting"]` | `<button>`s on the cancel page with `phx-click="cancel_meeting"` and `phx-click="keep_meeting"`, `disabled` while the request runs | shared (`MeetingPageBodies.cancel/1`); Quill and Rhythm render them in their own markup | `theme_booking_flow_test.exs`, `dispatcher_cancel_composition_test.exs`, visual harness (`cancel-meeting`) |
| A `<button>` reading "Choose New Time" (`[data-testid="reschedule-choose-time"]` in the shared body) | the reschedule page, navigating to the organiser's booking page with `reschedule_meeting_uid` | shared (`MeetingPageBodies.reschedule/1`); Quill and Rhythm render their own button | `theme_meeting_test_cases.ex` (found by its text), `default_pages_journey_test.exs` |
| A `<button>` reading "Schedule a New Meeting" | the cancel-confirmed page, navigating to `/` | shared (`MeetingPageBodies.cancel_confirmed/1`); Quill and Rhythm render their own button | `theme_meeting_test_cases.ex` (found by its text) |
| `[data-testid="<theme key>-payment-processing"]` and `[data-testid="<theme key>-payment-cancelled"]` | the payment return pages, which also load the theme's stylesheet | shared (`DefaultPages`) or theme | `payment_return_live/theme_shell_test.exs` |
| `[data-testid="poll-register-form"]`, `poll-name`, `poll-email`, `poll-register-submit`, `poll-vote-form`, `poll-save-votes`, `poll-participant-name` | the poll voting page | shared (`PollVotingComponents`) | `poll_voting_mount_test.exs`, visual harness |

A theme's own `scheduling-theme-<slug>.css` and the `<slug>-theme` class on the page are covered under [CSS Architecture](#css-architecture); the suites read them too (`theme_integration_test.exs`, `meeting_management_theme_test.exs`).

## Theme Customization System

### Background Options

Themes can offer users four types of backgrounds:

1. **Gradients** - CSS gradients defined in `Tymeslot.ThemeCustomizations.Presets.get_gradient_presets/0`
2. **Solid Colors** - User-selected hex colors
3. **Preset Images/Videos** - Pre-defined options stored in `/priv/static/`
4. **Custom Uploads**: user-uploaded images, videos or captions, for the fields the spec's option groups declare (`asset_fields/1`). `ThemeCustomizations.attach_asset/4` checks the file by its bytes (a WebVTT file must start with `WEBVTT`), stores it under a name of its own (`images/`, `videos/` or `captions/`) with an extension decided on the server (captions are always `.vtt`; an image or a video keeps the client's extension only when its kind takes it, and is refused otherwise), saves the owning group's `upload_changes/3` and, for a video, marks its field `pending` and queues its transcoding; the dashboard declares upload inputs only for declared fields, limited per kind by `UploadConstraints` (`.vtt` and 200 KB for captions).

A theme that shows captions renders them natively, through a `<track>` element, or as text (`textContent`, or `getCueAsHTML()`); never put `cue.text` into `innerHTML`, since an organiser's file would then write markup into the page. Consider stripping the file's WebVTT `STYLE` blocks too: a `::cue` rule with a background `url()` makes every visitor's browser fetch whatever address it names.

### Preset Assets Structure

Preset assets are organized in the static directory:

```
priv/static/
├── images/themes/backgrounds/   # Preset background images (and their -thumbnail files)
│   ├── artistic-studio.webp
│   ├── ocean-sunset.webp
│   └── ...
├── videos/backgrounds/          # Preset background videos
│   ├── blue-wave-desktop.webm   # Desktop WebM
│   ├── blue-wave-desktop.mp4    # Desktop MP4
│   ├── blue-wave-mobile.mp4     # Mobile optimized
│   ├── blue-wave-original.mp4   # Fallback for widths no other file covers
│   └── ...
└── images/ui/posters/           # Video posters (thumbnails)
    ├── blue-wave-thumbnail.jpg
    └── rhythm-background-poster.jpg
```

Booking pages and the dashboard picker both read preset images from `/images/themes/backgrounds/`; `Options.Background.preset_image_url/1` owns the path, and `descriptor/1` resolves a preset through it.

### Defining Presets

Presets are defined under `lib/tymeslot/theme_customizations/presets/`, one module per kind (`ColourSchemes`, `Gradients`, `Images`, `Videos`, `Covers`, `Accents`, `Fonts`), each holding its data and exporting `all/0`. Everything outside the catalogue reads them through the `Tymeslot.ThemeCustomizations.Presets` facade: `find_preset_by_id/2` and `take/2` for any kind, and the per-kind getters. A new kind of preset is a module there and one entry in the facade's private `kinds/0` map. A theme offers a preset only when its spec's group lists the id.

**Available Video Presets**:
- `"preset:rhythm-default"`
- `"preset:blue-wave"`
- `"preset:dancing-girl"`
- `"preset:leaves"`
- `"preset:light-green"`
- `"preset:space"`

**Available Image Presets**:
- `"preset:artistic-studio"`
- `"preset:rustic-farmhouse"`
- `"preset:space-satellite"`
- `"preset:elegant-still-life"`
- `"preset:ocean-sunset"`

**Available Cover Presets** (`Presets.Covers`, for an `Options.Cover` group's `presets:`; the last three are covers of their own under `/images/themes/covers/`, each entry recording its Pixabay `source`):
- `"elegant-still-life"`
- `"artistic-studio"`
- `"ocean-sunset"`
- `"rustic-farmhouse"`
- `"botanical"`
- `"studio-light"`
- `"paper-texture"`

## Advanced Video Features

### Video Container Rendering

For themes with video backgrounds, use the `VideoSources` shared component to render `<source>` elements inside your video container. Import it in your wrapper:

```elixir
import TymeslotWeb.Themes.Shared.VideoSources, only: [video_sources: 1]
```

Then use it in your wrapper template:

```heex
<div class="your-video-container">
  <video autoplay muted loop playsinline poster={@background.poster}>
    <.video_sources sources={@background.sources} />
  </video>
</div>
```

The source list comes from `Options.Background.descriptor/1`: an uploaded video's transcoded variants followed by the original, or a preset's four. `@background.poster` is the preset's poster (nil for uploads).

### Multi-Quality Video System

The video system automatically selects the best quality based on the filename suffix:
- `-desktop.webm`: Best quality for modern browsers
- `-desktop.mp4`: Standard desktop quality
- `-mobile.mp4`: Optimized for tablets and phones

## Multi-Lingual Support

### Overview

Tymeslot booking pages support internationalization (i18n) with automatic browser language detection.

**Supported Languages:**
- 🇬🇧 English (`en`)
- 🇩🇪 German (`de`)
- 🇺🇦 Ukrainian (`uk`)
- 🇫🇷 French (`fr`)
- 🇮🇹 Italian (`it`)
- 🇨🇿 Czech (`cs`)
- 🇵🇱 Polish (`pl`)
- 🇧🇷 Brazilian Portuguese (`pt`)
- 🇵🇹 European Portuguese (`pt_PT`; `pt-PT` as a language tag)
- 🇪🇸 Spanish (`es`)
- 🇳🇱 Dutch (`nl`), on booking pages and in guest email only (a booking-only locale, listed under `booking_only:` in `config :tymeslot, :locales`)

### Language Switcher Integration

`ThemeShell.chrome/1` renders the language switcher for every theme's wrapper, inside a container carrying the wrapper's `language_class`, and only when the page passes both `locale` and `language_dropdown_open`. `show_language_switcher` (derived by `prepare_wrapper_assigns/1`) adds `visible` or `hidden` to that container.

### Path Generation & Localization

Always use `PathHandlers` for internal links to preserve the user's locale:

```elixir
# Path with current locale and theme preserved
path = PathHandlers.build_path_with_locale(socket, @locale)
```

Use `LocalizationHelpers` for all date and time formatting:

```elixir
# Localized: "Wednesday, 15 March 2024"
LocalizationHelpers.format_date(@selected_date)
```


## Development Workflow

### Step-by-Step Implementation

Write the theme's persona sheet first ([Start from a story](#start-from-a-story)) and check its axes against the rubric. Then copy the shipped theme closest to the journey the sheet chose, rename its files and modules to your theme's name, and work through the [Summary Checklist](#summary-checklist) in order: it lists every file and line a new theme touches.

### What to Copy vs. What to Customize

**Don't copy at all** — the shared macro provides this automatically:
- `use TymeslotWeb.Themes.Shared.SchedulingLive, wrapper: …, steps: …` replaces all LiveView event handlers, state init, `render/1`, and shared module wiring
- No per-theme `state_machine.ex`: the journey engine (`Shared.Journey`) is shared

**Customize** (theme-specific):
- `wrapper:` and `steps:` (or a `journey:` of the theme's own) passed to `use SchedulingLive`
- `handle_theme_event/3` override: for events of your own (`theme:<name>` from a step template, on any step), ending with a catch-all clause that calls `super/3`; step navigation (`navigate_to_step`) and every canonical step event the engine handles are handled before it and cannot be overridden
- Wrapper component layout and design
- Step component templates and styles
- CSS modules and variables
- Meeting action component designs (use `<.meeting_detail_rows .../>` for the rows)

**Do not re-derive in your wrapper or step components** (already in socket assigns):
- `organizer_user_id`: set during mount by `OrganizerHelpers.handle_username_resolution/2` (`TymeslotWeb.Live.Scheduling.OrganizerHelpers`), with the rest of the organiser's context. Do not extract it from `organizer_profile` in the wrapper or a step component; read `@organizer_user_id` directly.

### Testing Your Theme

Run the production checklist to validate your theme:

```bash
# Test all registered themes
mix test test/tymeslot_web/live/themes/theme_production_checklist_test.exs

# Or test a specific theme
mix test test/tymeslot_web/live/themes/theme_production_checklist_test.exs --only theme:3
```

The checklist automatically verifies:
- Theme renders without crashing
- All meeting types display correctly
- Edge cases work (no meeting types, long names)
- Basic mobile readiness

The theme's `ThemeTestMatrix` entry adds it to `theme_contract_test.exs`, the shared booking-flow suites (which walk a booking through `BookingDriver`) and the e2e `embed_sizes_matrix_test.exs` (embed widths and short heights, run with `mix test.e2e`).

### Debugging Tips

**Common Issues**:

1. **Component not found**: Check aliases in theme module match component names
2. **CSS not loading**: Verify `theme.css` imports all modules in correct order
3. **State transitions broken**: Check the current moment's facts' `continue/1` and `back/1`, and the navigator (`Journey.Navigators.Paged` for the classic journey); a step event the engine drops is logged with the theme, the moment and the event
4. **`:questions` step skipped or stuck**: Confirm the meeting type actually has custom fields: `Journey.Facts.Answers.required?/1` is false without them, and `Paged` skips a moment none of whose facts the booking needs
5. **Availability not loading**: Ensure InfoHandlers are implemented
6. **Form submission fails**: Check BookingFlow integration

**Debug helpers**:

```elixir
# In LiveView mount, render, or handle_info
require Logger
Logger.debug("Socket assigns: #{inspect(socket.assigns)}")
```

## Best Practices

### Do's

✅ **Use the `SchedulingLive` macro** - It provides all common LiveView callbacks
✅ **Use shared modules** - the journey engine (`Shared.Journey`), EventHandlers, InfoHandlers, BookingFlow
✅ **Implement all required callbacks** - the compiler checks the behaviour; `theme_contract_test.exs` checks what each callback renders
✅ **Keep LiveView thin** - `live.ex` holds the `use SchedulingLive` line and, at most, your own event hooks; the page lives in the wrapper and step components
✅ **Use LocalizationHelpers** - For all date/time formatting
✅ **Test with production checklist** - Automated validation catches issues early
✅ **Start from a persona sheet** - its axes pass the rubric before any code is written; then copy the shipped theme closest to its journey

### Don'ts

❌ **Don't hardcode dates/times** - Always use LocalizationHelpers
❌ **Don't create a per-theme StateMachine** - the journey engine owns the flow; a theme changes its own journey (`journey:`), and what every theme needs goes in a fact, a navigator or `Journey.Runtime`
❌ **Don't duplicate shared logic** - Use the Shared.* modules
❌ **Don't mix theme and app styles** - Keep theme CSS isolated
❌ **Don't forget meeting actions** - Reschedule, cancel, cancel_confirmed required (or a `page_shell:`, which takes them from `Shared.DefaultPages`)
❌ **Don't over-engineer** - Start simple, add complexity only when needed

## Summary Checklist

Every place a new theme touches, in the order to add them (`aurora`, id `"3"`, as the example):

- [ ] **Persona sheet** at `docs/themes/aurora.md`, from the template in [Start from a story](#start-from-a-story) and linked from its list, its axes differing from every shipped theme's on at least three; `story:` and `axes:` in `theme.ex` are the sheet's, word for word (`persona_sheets_test.exs`)
- [ ] **Catalog facts** in `lib/tymeslot/themes/catalog.ex`: `id`, `key`, `name`, `heading_style`, `status` (start at `:beta`) and `customization_spec:`
- [ ] **Registry binding**: nothing to edit; the module must be `TymeslotWeb.Themes.Aurora.Theme` in `lib/tymeslot_web/themes/aurora/theme.ex` (`registry_test.exs` fails, naming the key, otherwise)
- [ ] **`theme.ex`**: one `use TymeslotWeb.Themes.Core.Theme, live_view:, preview_image:, description:, story:, axes:` (the description and the story `dgettext_noop/2` calls in one domain, the axes passing `theme_rubric_test.exs`), plus `voice:` if the theme words the shared booking lines its own way
- [ ] **Translations**: `mix gettext.extract --merge` adds the description's and the story's msgids (and a voice's lines, to `booking_voice.po`) to every locale's `dashboard_appearance.po`; translate it there, or CI's `gettext.extract --check-up-to-date` fails
- [ ] **`scheduling/live.ex`**: one `use TymeslotWeb.Themes.Shared.SchedulingLive, wrapper:, steps:`, with the aliases above it, naming your `scheduling/wrapper.ex` and all five steps (plus `length:`, so a meeting type offering several lengths lets the booker choose, and `series:`, so a meeting type offering a series can be booked as one); or `journey:` with moments of your own (see "Journeys: facts, moments and navigators" under Common Patterns)
- [ ] **Step components** under `scheduling/components/`: render-only LiveComponents that delegate `update/2` and `handle_event/3` to `Shared.StepEvents` (the questions step delegates `handle_event/3` to `Shared.CustomQuestions.Events` instead) and use the canonical event names, plus `theme:<name>` for an event of the theme's own, handled in `live.ex`'s `handle_theme_event/3`; the schedule step wires its navigation buttons to the `CalendarNavigation` boundary checks
- [ ] **Page templates**: either a `page_shell:` (recommended: one function component, the six pages from `Shared.DefaultPages`, with `shared/components/manage-pages.css` imported) or the six conventional modules, `meeting/` (`Reschedule`, `Cancel`, `CancelConfirmed`), `poll/voting.ex` and `payment/` (`Processing`, `Cancelled`), each with a `render/1`, or overrides of the generated render callbacks
- [ ] **Customisation spec**: a module that `use`s `Tymeslot.ThemeCustomizations.Spec` (see `QuillSpec`), the one `customization_spec:` names; options of the theme's own need a group module, a descriptor, their part of `tokens/2` and a panel (see [A theme with options of its own](#a-theme-with-options-of-its-own))
- [ ] **CSS tree** under `assets/css/scheduling/themes/aurora/`: `theme.css` importing `../../shared/entry.css` first, then `./modules/variables.css`, `../../shared/tokens.css`, `./modules/base.css`, `../../shared/embed.css` (the shared embed rules, which `entry.css` does not import), the theme's modules and the `shared/components/*.css` files it uses (every file in `REQUIRED_SHARED_IMPORTS` among them, or `mix css.check_tokens` fails naming it); `modules/variables.css` defining every token `mix css.check_tokens` requires (the scale tokens listed under [Token contract](#token-contract) included) and every colour; `modules/iframe.css` for the theme-specific embed rules; the `booker-card` hook class on each card (`ThemeShell` marks your outermost element `data-booker-root`, which the shared embed rules size, and the shared `SlotList` adds `booker-scroll`; a page grid of your own is sized in your `iframe.css`)
- [ ] **Build config**: nothing to add. `assets/css/scheduling/themes/aurora/theme.css` gives the theme its Tailwind profile (writing `scheduling-theme-aurora.css`), its `tailwind_aurora` dev watcher and its `assets.build`/`assets.minify` entries, all derived by `config/theme_stylesheets.exs`; restart the dev server to pick up a new directory
- [ ] **Preview image** at `priv/static/images/ui/theme-previews/aurora-theme-preview.webp`, the path `preview_image:` names
  The file is a static screenshot, so it does not follow the theme: retake it after a redesign, overwriting it in place (never rename it; the test support themes point at the Quill image). Take the 1280x800 `<key>__plain__overview__vp-1280x800.png` shot of the theme from the visual harness (`plans/visual/` at the project root, seeded organisers; the organiser's name must not be the seed's "Debug Theme" profile), crop it to its top 1280x800 if the page is taller, then `convert in.png -crop 1280x800+0+0 +repage -resize '1406x878!' -quality 85 aurora-theme-preview.webp`. The picker image is 1406x878. Run `mix assets.deploy` before judging it outside dev (production serves digested, precompressed copies).
- [ ] **`ThemeTestMatrix` entry** in `test/support/theme_test_matrix.ex`, with `fixture: false` and `schedule_view: :calendar` (a calendar of days, then the chosen day's times) or `:week_grid` (the shared `WeekGrid`) (`fixture: true` marks a test-only theme registered through `config :tymeslot, :extra_themes` in `config/test.exs`: the booking, approval and race suites and the contract suites run it through `registered/0`, while the suites tied to the shipped themes' own design and the e2e embed matrix (`all/0`) skip it)
- [ ] **The markup contract** on every moment (§"The markup contract"): `data-fact` on each choice, `data-intent` on each way on, back, to submit and to start again; `markup_contract_test.exs` and `booking_driver_test.exs` then cover the theme once it is registered
- [ ] Optional: **`onboarding_preview/1`** (see Quill's `onboarding_preview.ex`), so the onboarding wizard shows the theme's shape instead of the generic mock
- [ ] Optional, with option groups of its own: a panel module for each (one that `use`s `ThemeCustomization.Panel`), named in `option_panels:` on `use TymeslotWeb.Themes.Core.Theme`
- [ ] Optional, with a video background: a `phx-hook` on the video container, either an existing hook (`QuillVideo` for one looping video) or your own in `assets/js/video_hooks.js`, registered in `assets/js/bundles/public.js`

Then verify:

- [ ] `mix test` passes, including `theme_contract_test.exs` and the production checklist, and `mix css.check_tokens` is green
- [ ] Standalone (`/{username}?theme=3`) and embedded pages render at every size: no viewport breakpoints inside the card, and the iframe grows and shrinks with content, with no internal scrollbar in unconstrained inline embeds
- [ ] Set the Catalog `status` to `:active`, which puts the theme in the dashboard and onboarding pickers
- [ ] Localisation works for all supported languages
- [ ] Every background kind the spec offers renders, and the customisation panel saves each option
