defmodule Tymeslot.Onboarding.DashboardTour do
  @moduledoc """
  Step catalog for the post-onboarding dashboard tour shown on first dashboard visit.

  Each step is a map of:

    * `:id` — unique atom identifying the step
    * `:anchor` — string matching a `data-tour="..."` attribute in the dashboard
      layout, or `nil` for a centred (non-spotlit) step
    * `:placement` — one of `:top`, `:bottom`, `:left`, `:right`, `:bottom_end`,
      `:center`
    * `:title` — gettext-translated headline string
    * `:body` — gettext-translated body string
    * `:requires` — condition key the caller's context must satisfy for the step
      to appear, or `nil` for a step that is always shown

  Anchors that only render under some condition are what `:requires` is for.
  Resolving the list against a context drops such a step outright, rather than
  letting the client spotlight a missing element, time out, and skip it, which
  leaves the host watching the progress count jump a number.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  @type placement :: :top | :bottom | :left | :right | :bottom_end | :center

  @type step :: %{
          id: atom(),
          anchor: String.t() | nil,
          placement: placement(),
          title: String.t(),
          body: String.t(),
          requires: atom() | nil
        }

  @typedoc """
  What the dashboard is rendering: whether each `:requires` condition holds,
  where an absent key means it doesn't, and the anchors the browser looked for
  and didn't find.
  """
  @type context :: %{
          optional(:checklist_visible?) => boolean(),
          optional(:missing_anchors) => [String.t()]
        }

  @typedoc """
  Where the tour stands: the step to show, its place (from 0) among the
  `:total` steps shown, and the ids of the steps on either side of it.
  """
  @type position :: %{
          step: step(),
          index: non_neg_integer(),
          total: pos_integer(),
          previous: atom() | nil,
          next: atom() | nil
        }

  @doc """
  The steps to show on a dashboard described by `context`.

  Steps declaring a `:requires` key appear only when `context` marks that
  condition true, and a step whose anchor is missing doesn't appear; every
  other step is always present.
  """
  @spec steps(context()) :: [step()]
  def steps(context), do: Enum.filter(catalog(), &shown?(&1, context))

  @doc """
  Where a tour that has reached the step `id` stands on a dashboard described
  by `context`.

  An anchor can leave the page while the tour runs, so the position is worked
  out afresh from the step's id: a step that is no longer shown gives way to the
  one after it, and is passed over on the way back. The last step is centred and
  unconditional, so there is always one to show.
  """
  @spec position(atom(), context()) :: position()
  def position(id, context) do
    {before, from} = Enum.split_while(catalog(), &(&1.id != id))
    earlier = Enum.filter(before, &shown?(&1, context))
    [step | later] = Enum.filter(from, &shown?(&1, context))
    index = length(earlier)

    %{
      step: step,
      index: index,
      total: index + 1 + length(later),
      previous: step_id(List.last(earlier)),
      next: step_id(List.first(later))
    }
  end

  defp step_id(nil), do: nil
  defp step_id(%{id: id}), do: id

  defp shown?(%{requires: condition, anchor: anchor}, context) do
    (is_nil(condition) or Map.get(context, condition, false)) and
      anchor not in Map.get(context, :missing_anchors, [])
  end

  @spec catalog() :: [step()]
  defp catalog do
    [
      %{
        id: :welcome,
        anchor: nil,
        placement: :center,
        requires: nil,
        title: dgettext("onboarding", "Welcome to your Tymeslot dashboard"),
        body: dgettext("onboarding", "Take 30 seconds to learn where everything lives.")
      },
      %{
        id: :sidebar_nav,
        anchor: "sidebar-nav",
        placement: :right,
        requires: nil,
        title: dgettext("onboarding", "Everything lives here"),
        body:
          dgettext(
            "onboarding",
            "Your calendar is home. Meetings, availability, integrations, and your profile are all one click away."
          )
      },
      # `:bottom`, not `:top`: on the calendar this strip is pinned just under
      # the header, so there is no room for a tooltip above it. The checklist
      # hides itself once setup is complete or the host closes it, hence
      # `:requires`.
      %{
        id: :quick_actions,
        anchor: "quick-actions",
        placement: :bottom,
        requires: :checklist_visible?,
        title: dgettext("onboarding", "Your setup checklist"),
        body:
          dgettext(
            "onboarding",
            "Open it to connect a calendar, customise your booking page, and share your link. It disappears once every step is done."
          )
      },
      %{
        id: :user_menu,
        anchor: "user-menu",
        placement: :bottom_end,
        requires: nil,
        title: dgettext("onboarding", "Your account"),
        body: dgettext("onboarding", "Account settings and log out are here in the top-right.")
      },
      # A new account starts with a meeting type, which the host may have
      # deleted since, so the text must be true with none, one or several.
      %{
        id: :done,
        anchor: nil,
        placement: :center,
        requires: nil,
        title: dgettext("onboarding", "You're set"),
        body:
          dgettext(
            "onboarding",
            "Meeting types are what people book with you. Add, change or remove them any time from the menu."
          )
      }
    ]
  end
end
