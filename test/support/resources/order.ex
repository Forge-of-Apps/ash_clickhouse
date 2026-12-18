defmodule AshClickhouse.Test.Resource.Order do
  @moduledoc "A table read through expression calculations."

  use Ash.Resource,
    domain: AshClickhouse.Test.Domain,
    data_layer: AshClickhouse.DataLayer

  clickhouse do
    table("orders")
    repo(AshClickhouse.TestRepo)
    engine("MergeTree()")
    options("order by item")
  end

  actions do
    defaults([:read, :create])
    default_accept(:*)
  end

  attributes do
    attribute :id, AshClickhouse.Type.ChUUID do
      primary_key?(true)
      allow_nil?(false)
      writable?(false)
      default(&Ash.UUIDv7.generate/0)
    end

    attribute(:item, AshClickhouse.Type.ChString, public?: true, allow_nil?: false)
    attribute(:quantity, AshClickhouse.Type.ChUint32, public?: true, allow_nil?: false)

    attribute(:unit_price, AshClickhouse.Type.ChDecimal,
      public?: true,
      allow_nil?: false,
      constraints: [precision: 18, scale: 4]
    )

    attribute(:weight, AshClickhouse.Type.ChFloat64, public?: true, allow_nil?: false)
  end

  calculations do
    calculate(:total, :decimal, expr(unit_price * quantity), public?: true)
    calculate(:doubled_total, :decimal, expr(total * 2), public?: true)
    calculate(:total_as_float, :float, expr(unit_price * quantity), public?: true)

    calculate(:total_as_float32, AshClickhouse.Type.ChFloat32, expr(unit_price * quantity),
      public?: true
    )

    calculate(:total_weight, :decimal, expr(weight * quantity),
      public?: true,
      constraints: [precision: 18, scale: 2]
    )

    calculate(:bulk?, :boolean, expr(quantity > 2), public?: true)
    calculate(:heavy_weight, :float, expr(if weight > 1, do: weight), public?: true)
    calculate(:label, :string, expr(item <> " ×" <> type(quantity, :string)), public?: true)
    calculate(:quantity_text, :string, expr(type(quantity, :string)), public?: true)
    calculate(:doubled_weight, :decimal, expr(weight * 2), public?: true)
    calculate(:rounded_weight, :float, expr(round(weight, 1)), public?: true)
    calculate(:item_length, :integer, expr(string_length(item)), public?: true)
    calculate(:label_length, :integer, expr(string_length(label)), public?: true)
    calculate(:label_bytes, :integer, expr(string_length(label, :bytes)), public?: true)
    calculate(:catalogued_on, :date, expr(fragment("toDate32('1960-01-01')")), public?: true)

    calculate(:size, :atom, expr(fragment("if(? > 2, 'bulk', 'single')", quantity)),
      public?: true,
      constraints: [one_of: [:bulk, :single]]
    )

    calculate :packed_weight,
              :float,
              expr(fragment("? * ? + ?", weight, quantity, ^arg(:packing))) do
      public?(true)
      argument(:packing, :float, allow_nil?: false)
    end
  end
end
