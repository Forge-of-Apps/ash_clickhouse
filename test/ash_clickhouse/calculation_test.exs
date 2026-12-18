defmodule AshClickhouse.CalculationTest do
  use AshClickhouse.RepoCase, async: true

  alias AshClickhouse.Test.Resource.Order

  require Ash.Query

  setup do
    TestRepo.query!("TRUNCATE TABLE orders")

    Ash.bulk_create!(
      [
        %{item: "a", quantity: 3, unit_price: Decimal.new("1.5"), weight: 0.5},
        %{item: "b", quantity: 1, unit_price: Decimal.new("10.25"), weight: 2.0},
        %{item: "c", quantity: 7, unit_price: Decimal.new("0.1"), weight: 1.25}
      ],
      Order,
      :create
    )

    :ok
  end

  defp read!(query), do: query |> Ash.Query.sort(item: :asc) |> Ash.read!()

  test "an expression calculation is computed in the query" do
    assert Order
           |> Ash.Query.load(packed_weight: %{packing: 0.5})
           |> read!()
           |> Enum.map(& &1.packed_weight) ==
             [2.0, 2.5, 9.25]
  end

  test "a calculation built on another one is computed in the query" do
    assert Order |> Ash.Query.load(:doubled_total) |> read!() |> Enum.map(& &1.doubled_total) ==
             [Decimal.new("9.0000"), Decimal.new("20.5000"), Decimal.new("1.4000")]
  end

  test "a calculation comes back as its type when ClickHouse has one for it" do
    orders =
      Order
      |> Ash.Query.load([
        :total_as_float,
        :total_as_float32,
        :total_weight,
        :bulk?,
        :heavy_weight,
        :catalogued_on
      ])
      |> read!()

    assert Enum.map(
             orders,
             &{&1.total_as_float, &1.total_as_float32, &1.total_weight, &1.bulk?, &1.heavy_weight,
              &1.catalogued_on}
           ) == [
             {4.5, 4.5, Decimal.new("1.50"), true, nil, ~D[1960-01-01]},
             {10.25, 10.25, Decimal.new("2.00"), false, 2.0, ~D[1960-01-01]},
             {0.7, 0.699999988079071, Decimal.new("8.75"), true, 1.25, ~D[1960-01-01]}
           ]
  end

  test "a calculation is loaded through its type, as a column is" do
    orders =
      Order
      |> Ash.Query.load([:total, :label, :quantity_text, :doubled_weight, :size])
      |> read!()

    assert Enum.map(orders, &{&1.total, &1.label, &1.quantity_text, &1.doubled_weight, &1.size}) ==
             [
               {Decimal.new("4.5000"), "a ×3", "3", Decimal.new("1.0"), :bulk},
               {Decimal.new("10.2500"), "b ×1", "1", Decimal.new("4.0"), :single},
               {Decimal.new("0.7000"), "c ×7", "7", Decimal.new("2.5"), :bulk}
             ]
  end

  test "a calculation applies Ash's functions to ClickHouse columns" do
    orders =
      Order
      |> Ash.Query.load([:rounded_weight, :item_length, :label_length, :label_bytes])
      |> read!()

    assert Enum.map(orders, &{&1.rounded_weight, &1.item_length, &1.label_length, &1.label_bytes}) ==
             [{0.5, 1, 4, 5}, {2.0, 1, 4, 5}, {1.2, 1, 4, 5}]

    assert Order |> Ash.Query.filter(contains(item, "b")) |> read!() |> Enum.map(& &1.item) ==
             ["b"]
  end

  test "Ash.calculate evaluates in ClickHouse what Ash cannot in Elixir" do
    assert Ash.calculate(Order, :packed_weight,
             refs: %{weight: 2.0, quantity: 3},
             args: %{packing: 0.5}
           ) == {:ok, 6.5}

    assert Ash.calculate(Order, :size, refs: %{quantity: 3}) == {:ok, :bulk}
  end

  test "a read sorts by a calculation before it limits" do
    Ash.create!(Order, %{item: "d", quantity: 1, unit_price: Decimal.new("100"), weight: 1.0})

    assert Order
           |> Ash.Query.sort(total: :desc)
           |> Ash.Query.limit(2)
           |> Ash.read!()
           |> Enum.map(& &1.item) == ["d", "b"]
  end

  test "a read sorts by a calculation with arguments" do
    assert Order
           |> Ash.Query.sort(packed_weight: {%{packing: 1.0}, :desc})
           |> Ash.read!()
           |> Enum.map(& &1.item) == ["c", "b", "a"]
  end

  test "a read filters by a calculation" do
    assert Order |> Ash.Query.filter(total > 1 and bulk?) |> read!() |> Enum.map(& &1.item) == [
             "a"
           ]

    assert Order
           |> Ash.Query.filter(packed_weight(packing: 0.5) > 2.0)
           |> read!()
           |> Enum.map(& &1.item) == ["b", "c"]
  end
end
