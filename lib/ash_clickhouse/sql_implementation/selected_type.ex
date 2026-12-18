defmodule AshClickhouse.SqlImplementation.SelectedType do
  @moduledoc false
  use Ecto.ParameterizedType

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def type(%{ch_type: nil}), do: :any
  def type(%{ch_type: ch_type}), do: {:parameterized, {Ch, ch_type}}

  @impl true
  def cast(value, %{type: type, constraints: constraints}),
    do: Ash.Type.cast_input(type, value, constraints)

  @impl true
  def load(value, _loader, %{type: type, constraints: constraints}) do
    case Ash.Type.cast_stored(type, value, constraints) do
      {:ok, value} -> {:ok, value}
      _error -> :error
    end
  end

  @impl true
  def dump(value, _dumper, %{type: type, constraints: constraints}) do
    case Ash.Type.dump_to_native(type, value, constraints) do
      {:ok, value} -> {:ok, value}
      _error -> :error
    end
  end
end
