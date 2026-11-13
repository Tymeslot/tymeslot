defmodule Tymeslot.Security.EncryptedStorage do
  @moduledoc """
  Behaviour for domain context modules that persist encrypted credentials.

  Implementing this on a context module lets `Tymeslot.Security.CredentialReencryption`
  discover which table and columns hold at-rest secrets for that domain without
  reaching past the context boundary into its internal schema. The context is
  expected to delegate to its own schema's `encrypted_credential_fields/0` (and
  `__schema__(:source)`) internally — the schema remains the authoritative source,
  the context merely re-exposes it through the public boundary.

  Any new integration that stores encrypted credentials should implement this
  callback on its context module.
  """

  @typedoc """
  An encrypted column. A bare name holds values written by
  `Tymeslot.Security.Encryption.encrypt/1`. A column whose values are bound to
  their row with `Encryption.encrypt/2` names the row fields its context is
  computed from and the function computing it, so the re-encryption sweep can
  read and rewrite each value under the same context.
  """
  @type column :: atom() | {atom(), {row_fields :: [atom()], (map() -> String.t())}}

  @typedoc "A table and the encrypted columns the domain owns in it."
  @type table :: {table_source :: String.t(), columns :: [column()]}

  @doc """
  Returns the table source and the encrypted columns the domain owns, or a
  list of them for a domain keeping encrypted columns in several tables.
  """
  @callback encrypted_storage() :: table() | [table()]

  @doc "The column a declaration names."
  @spec column_name(column()) :: atom()
  def column_name({name, {_fields, _context_fun}}), do: name
  def column_name(name) when is_atom(name), do: name

  @doc """
  The encryption context of a column's value in `row`: `nil` for a column
  without one. `row` must hold the declared row fields (`row_fields/1`).
  """
  @spec context(column(), map()) :: String.t() | nil
  def context({_name, {_fields, context_fun}}, row), do: context_fun.(row)
  def context(name, _row) when is_atom(name), do: nil

  @doc "The row fields, besides the columns, needed to compute the columns' contexts."
  @spec row_fields([column()]) :: [atom()]
  def row_fields(columns) do
    columns
    |> Enum.flat_map(fn
      {_name, {fields, _context_fun}} -> fields
      _name -> []
    end)
    |> Enum.uniq()
  end
end
