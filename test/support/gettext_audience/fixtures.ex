# Fixture modules for `Tymeslot.GettextAudience.Graph`'s tests. Each one is the
# smallest module that compiles to one of the abstract-code shapes the graph
# must read: a remote call, a call inside a closure, a function-component
# capture, a live component passed as data, a non-literal domain, and the two
# audience declarations. `Guest.render/1` reaches one host-domain string,
# `Helper.label/0`'s, and `Themed` names host-domain strings both in a
# `host_functions` entry and in a sibling that is not exempt.

defmodule Tymeslot.GettextAudience.Fixtures.Helper do
  @moduledoc false
  use Gettext, backend: TymeslotWeb.Gettext

  @spec label() :: String.t()
  def label, do: dgettext("dashboard_common", "Fixture label")
end

defmodule Tymeslot.GettextAudience.Fixtures.Components do
  @moduledoc false
  use Phoenix.Component
  use Gettext, backend: TymeslotWeb.Gettext

  attr :label, :string, required: true

  @spec chip(map()) :: Phoenix.LiveView.Rendered.t()
  def chip(assigns) do
    ~H"""
    <span>{@label} {dgettext("booking", "Fixture chip")}</span>
    <.local_comp />
    """
  end

  attr :tone, :string, default: "plain"

  @spec local_comp(map()) :: Phoenix.LiveView.Rendered.t()
  def local_comp(assigns) do
    ~H"""
    <em class={@tone}>{dgettext("booking_errors", "Fixture local")}</em>
    """
  end
end

defmodule Tymeslot.GettextAudience.Fixtures.Plurals do
  @moduledoc false
  use Gettext, backend: TymeslotWeb.Gettext

  @spec votes(non_neg_integer()) :: String.t()
  def votes(n), do: dngettext("booking_polls", "1 fixture vote", "%{count} fixture votes", n)

  @spec seats(non_neg_integer()) :: String.t()
  def seats(n),
    do: dpngettext("booking_sessions", "fixture", "1 seat", "%{count} seats", n)
end

defmodule Tymeslot.GettextAudience.Fixtures.Defaults do
  @moduledoc false
  use Gettext, backend: TymeslotWeb.Gettext

  @spec function_call() :: String.t()
  def function_call, do: Gettext.gettext(TymeslotWeb.Gettext, "Fixture default")

  @spec bare_macro() :: String.t()
  def bare_macro, do: gettext("Fixture bare default")
end

defmodule Tymeslot.GettextAudience.Fixtures.GuestLive do
  @moduledoc false
  use Phoenix.LiveView
  use Gettext, backend: TymeslotWeb.Gettext

  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <p>{dgettext("booking_manage", "Fixture nested")}</p>
    """
  end
end

defmodule Tymeslot.GettextAudience.Fixtures.HostOnly do
  @moduledoc false
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :host

  @spec banner() :: String.t()
  def banner, do: dgettext("dashboard_home", "Fixture banner")
end

defmodule Tymeslot.GettextAudience.Fixtures.Dynamic do
  @moduledoc false

  @spec f(String.t()) :: String.t()
  def f(domain), do: Gettext.dgettext(TymeslotWeb.Gettext, domain, "x")
end

defmodule Tymeslot.GettextAudience.Fixtures.Comp do
  @moduledoc false
  use Phoenix.LiveComponent
  use Gettext, backend: TymeslotWeb.Gettext

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <p>{dgettext("errors", "Fixture error")}</p>
    """
  end
end

defmodule Tymeslot.GettextAudience.Fixtures.Guest do
  @moduledoc false
  use Phoenix.Component
  use TymeslotWeb.Gettext.Audience, :guest

  import Tymeslot.GettextAudience.Fixtures.Components

  alias Tymeslot.GettextAudience.Fixtures.Comp
  alias Tymeslot.GettextAudience.Fixtures.GuestLive
  alias Tymeslot.GettextAudience.Fixtures.Helper
  alias Tymeslot.GettextAudience.Fixtures.HostOnly
  alias Tymeslot.GettextAudience.Fixtures.Plurals

  def render(assigns) do
    assigns = assign(assigns, label: Helper.label(), banner: HostOnly.banner())

    ~H"""
    <.chip label={@label} />
    <p>{@banner}</p>
    <.live_component module={Comp} id="fixture-comp" />
    """
  end

  @spec nested(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Rendered.t()
  def nested(socket), do: live_render(socket, GuestLive, id: "fixture-nested")

  @spec handlers() :: list()
  def handlers, do: [{Helper, :label, []}, {Plurals, :votes}]

  @spec labels(list()) :: [String.t()]
  def labels(items), do: Enum.map(items, fn _item -> Helper.label() end)
end

defmodule Tymeslot.GettextAudience.Fixtures.Themed do
  @moduledoc false
  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, [:guest, host_functions: [story: 0]]

  def render(_assigns), do: dgettext("booking", "Fixture page")

  @spec story() :: String.t()
  def story, do: dgettext("dashboard_appearance", "Fixture story")

  @spec caption() :: String.t()
  def caption, do: dgettext("dashboard_appearance", "Fixture caption")
end
