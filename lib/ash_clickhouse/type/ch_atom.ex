defmodule AshClickhouse.Type.ChAtom do
  @constraints [
    one_of: [
      type: :any,
      doc: "Allows constraining the value of an atom to a pre-defined list"
    ],
    unsafe_to_atom?: [
      type: :boolean,
      default: false,
      doc:
        "Allows casting to atoms that don't yet exist in the system. See https://security.erlef.org/secure_coding_and_deployment_hardening/atom_exhaustion.html for more."
    ]
  ]
  @moduledoc """
  Stores an atom as a string in the database

  Registered as `:ch_atom` where short type names are configured (see
  `AshClickhouse`); an attribute can always name this module instead.

  ### Constraints

  #{Spark.Options.docs(@constraints)}
  """
  use Ash.Type

  require AshClickhouse.Type.Helper

  AshClickhouse.Type.Helper.graphql_type(__MODULE__, :ch_atom, :string)

  @impl true
  def acts_as(_constraints), do: :atom

  @impl true
  def storage_type(constraints) do
    {:parameterized, {Ch, ch_type(constraints)}}
  end

  def ch_type(constraints) do
    Ch.Types.string()
    |> maybe_nullable(constraints[:nullable?])
    |> Ch.Types.low_cardinality()
  end

  defp maybe_nullable(type, true), do: Ch.Types.nullable(type)
  defp maybe_nullable(type, _), do: type

  @impl true
  def constraints, do: @constraints

  @impl true
  def matches_type?(v, _) do
    is_atom(v)
  end

  @impl true
  def generator(constraints) do
    # We don't want to create tons of atoms.
    one_of = constraints[:one_of] || [:example, :atom, :value]
    StreamData.member_of(one_of)
  end

  def apply_constraints(nil, _), do: {:ok, nil}

  def apply_constraints(value, constraints) do
    errors =
      Enum.reduce(constraints, [], fn
        {:one_of, atom_list}, errors ->
          if Enum.member?(atom_list, value) do
            errors
          else
            [
              [
                message: "atom must be one of %{atom_list}, got: %{value}",
                atom_list: Enum.join(atom_list, ", "),
                value: value
              ]
              | errors
            ]
          end

        _, errors ->
          errors
      end)

    case errors do
      [] -> {:ok, value}
      errors -> {:error, errors}
    end
  end

  @impl true
  def cast_atomic(new_value, _constraints) do
    {:atomic, new_value}
  end

  @impl true
  def cast_input(value, _) when is_atom(value) do
    {:ok, value}
  end

  def cast_input("", _), do: {:ok, nil}

  def cast_input(value, constraints) when is_binary(value), do: cast_value(value, constraints)

  def cast_input(_value, _), do: :error

  @impl true
  def cast_stored(nil, _), do: {:ok, nil}

  def cast_stored(value, constraints) when is_binary(value), do: cast_value(value, constraints)

  def cast_stored(_, _), do: :error

  # sobelow_skip ["DOS.StringToAtom"]
  defp cast_value(value, constraints) when is_binary(value) do
    if constraints[:unsafe_to_atom?] do
      {:ok, String.to_atom(value)}
    else
      {:ok, String.to_existing_atom(value)}
    end
  rescue
    ArgumentError ->
      :error
  end

  @impl true
  def dump_to_native(nil, _), do: {:ok, nil}

  def dump_to_native(value, constraints) when is_atom(value) do
    Ch.dump(to_string(value), nil, ch_type(constraints))
  end

  def dump_to_native(_, _), do: :error
end
