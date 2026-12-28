defmodule Tymeslot.AddressForm do
  @moduledoc """
  The form of address the current process's text is rendered in, informal or
  formal (German *du* or *Sie*).

  A translation writes the words that differ as `<<usual|other>>`, the
  language's usual form first
  (`TymeslotWeb.Gettext.AddressFormInterpolation`). Which form that second
  text is in differs by language and is listed in
  `config :tymeslot, :address_forms`; a language missing there has one form.

  The form chosen is process state, like the Gettext locale. With none set,
  every language reads in its usual form. `Tymeslot.Infrastructure.Tasks`
  carries it into the tasks it starts.
  """

  alias Tymeslot.AppEnv

  @type form :: :informal | :formal

  @key __MODULE__

  @doc "Sets the current process's form; `nil` returns every language to its usual one."
  @spec put(form() | nil) :: :ok
  def put(nil) do
    Process.delete(@key)
    :ok
  end

  def put(form) when form in [:informal, :formal] do
    Process.put(@key, form)
    :ok
  end

  @doc "The current process's form, `nil` for each language's usual one."
  @spec current() :: form() | nil
  def current, do: Process.get(@key)

  @doc "Runs `fun` in `form` and restores the previous one, also when `fun` raises."
  @spec with_form(form() | nil, (-> result)) :: result when result: var
  def with_form(form, fun) when is_function(fun, 0) do
    previous = current()
    put(form)

    try do
      fun.()
    after
      put(previous)
    end
  end

  @doc "The form `locale`'s second text is in, `nil` when the language has one form."
  @spec alternative(String.t()) :: form() | nil
  def alternative(locale), do: Map.get(alternatives(), locale)

  @doc "The languages with a second form, each with the form it is."
  @spec alternatives() :: %{String.t() => form()}
  def alternatives, do: AppEnv.get_env(:tymeslot, :address_forms, %{})

  @doc "Whether the current form is the one the current locale's second text is in."
  @spec second?() :: boolean()
  def second? do
    case current() do
      nil -> false
      form -> alternative(Gettext.get_locale(TymeslotWeb.Gettext)) == form
    end
  end
end
