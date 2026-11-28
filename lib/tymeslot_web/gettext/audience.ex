defmodule TymeslotWeb.Gettext.Audience do
  @moduledoc """
  Declares who reads the strings a module renders, so that a booking-only
  locale can be proven to translate everything a guest sees and nothing more.

      use TymeslotWeb.Gettext.Audience, :guest
      use TymeslotWeb.Gettext.Audience, [:guest, host_functions: [story: 0]]
      use TymeslotWeb.Gettext.Audience, :host

  - `:guest`: the module renders for a guest (a booking page, an attendee
    email). It is a root of the boundary analysis: every gettext domain its
    functions can reach must be one of `guest_domains/0`.
  - `:host`: strings in this module never reach a guest, because it renders
    under a signed-in user's locale or only for the host. It is a barrier: the
    analysis does not follow calls into it.

  A `:guest` module may name functions that only the host ever sees (a theme's
  preview story, its gallery metadata) in `host_functions`; those functions are
  exempt from the guest rule. `host_functions` is rejected on a `:host` module,
  where every function is already exempt.

  A boundary test reads these declarations from the compiled modules and walks
  their call graph, so every branch counts, not only the one a fixture renders.
  Declare `:guest` on the modules a guest's request enters (booking LiveViews,
  theme components, guest email templates), `:host` on modules a guest module
  calls but whose strings are the host's (the host's own previews, dashboard
  helpers it shares), and nothing on plain helpers: they are judged by whoever
  reaches them.

  The declarations are persisted module attributes and cost nothing at runtime.
  """

  @guest_domains ~w(
    booking booking_confirmation booking_errors booking_manage booking_payments
    booking_polls booking_series booking_sessions booking_voice common datetime
    emails emails_booking emails_booking_changes emails_booking_requests
    emails_booking_series emails_polls embed errors errors_input meeting_types
  )

  @type audience :: :guest | :host

  defmacro __using__(opts) do
    {audience, host_functions} = parse!(opts)

    quote do
      Module.register_attribute(__MODULE__, :gettext_audience, persist: true)
      Module.register_attribute(__MODULE__, :gettext_host_functions, persist: true)
      @gettext_audience unquote(audience)
      @gettext_host_functions unquote(host_functions)
    end
  end

  @doc "The gettext domains a guest may see, sorted."
  @spec guest_domains() :: [String.t()]
  def guest_domains, do: @guest_domains

  @doc "The audience `module` declares, or `nil` when it declares none."
  @spec audience(module()) :: audience() | nil
  def audience(module) do
    case attribute(module, :gettext_audience) do
      [audience] -> audience
      nil -> nil
    end
  end

  @doc "The functions a `:guest` module exempts as host-only, `[]` for any other."
  @spec host_functions(module()) :: [{atom(), arity()}]
  def host_functions(module), do: attribute(module, :gettext_host_functions) || []

  defp attribute(module, key), do: Keyword.get(module.module_info(:attributes), key)

  defp parse!(audience) when audience in [:guest, :host], do: parse!([audience])

  defp parse!([audience | opts]) when audience in [:guest, :host] do
    case Keyword.validate(opts, host_functions: []) do
      {:ok, [host_functions: []]} ->
        {audience, []}

      {:ok, [host_functions: _host_functions]} when audience == :host ->
        raise ArgumentError,
              "host_functions are only allowed on a :guest module; " <>
                "every function of a :host module is already host-only"

      {:ok, [host_functions: host_functions]} ->
        {audience, validate_host_functions!(host_functions)}

      {:error, unknown} ->
        raise ArgumentError, "unknown Audience options: #{inspect(unknown)}"
    end
  end

  defp parse!(other) do
    raise ArgumentError,
          "expected :guest, :host or [:guest, host_functions: [...]], got: #{inspect(other)}"
  end

  defp validate_host_functions!(host_functions) do
    if is_list(host_functions) and
         Enum.all?(
           host_functions,
           &match?({name, arity} when is_atom(name) and is_integer(arity) and arity >= 0, &1)
         ) do
      host_functions
    else
      raise ArgumentError,
            "host_functions must be a keyword list of name: arity, got: #{inspect(host_functions)}"
    end
  end
end
