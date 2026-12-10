defmodule Tymeslot.Security.EncryptedStorage do
  @moduledoc """
  Behaviour for domain context modules that persist encrypted credentials.

  Implementing this on a context module lets `Tymeslot.Security.CredentialReencryption`
  discover which table and columns hold at-rest secrets for that domain without
  reaching past the context boundary into its internal schema. The context is
  expected to delegate to its own schema (`__schema__(:source)` and the schema's
  list of encrypted columns) internally: the schema remains the authoritative
  source, the context merely re-exposes it through the public boundary.

  A column is declared by name when its values are written with
  `Tymeslot.Security.Encryption.encrypt/1`. A column whose values are bound to
  their row with `Encryption.encrypt/2` is declared as
  `{column, {row_fields, context_fun}}`: the sweep and the key report read the
  listed row fields with each row and open and rewrite the value under
  `context_fun.(row)`.

  Any new integration that stores encrypted credentials should implement this
  callback on its context module.
  """

  @typedoc """
  An encrypted column. A bare name holds values written by
  `Tymeslot.Security.Encryption.encrypt/1`. A column whose values are bound to
  their row with `Encryption.encrypt/2` names the row fields its context is
  computed from and the function computing it, so the re-encryption sweep can
  read and rewrite each value under the same context.

  A context must be non-empty, unique across every table and column, and
  prefixed with the table source (`"user_sending_identities:password:42:587:smtp.example.com"`),
  so no two columns can ever share one and accept each other's values.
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
  without one. `row` must hold the fields `select_fields/1` lists.
  """
  @spec context(column(), map()) :: String.t() | nil
  def context({_name, {_fields, context_fun}}, row), do: context_fun.(row)
  def context(name, _row) when is_atom(name), do: nil

  @doc """
  The fields to read with each row of a table: its encrypted columns and the
  row fields their contexts are computed from, without duplicates. Never
  includes `:id`, which the reader always selects.
  """
  @spec select_fields([column()]) :: [atom()]
  def select_fields(columns) do
    columns
    |> Enum.flat_map(fn
      {name, {fields, _context_fun}} -> [name | fields]
      name -> [name]
    end)
    |> Enum.uniq()
    |> List.delete(:id)
  end
end
