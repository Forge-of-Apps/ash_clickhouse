defmodule AshClickhouse.TestRepo.Migrations.CreateOrders do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE orders (
      id UUID,
      item String,
      quantity UInt32,
      unit_price Decimal(18, 4),
      weight Float64
    ) ENGINE = MergeTree()
        ORDER BY item
    """
  end

  def down do
    execute "DROP TABLE orders"
  end
end
