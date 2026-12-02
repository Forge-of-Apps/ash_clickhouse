defmodule AshClickhouse.MigrationGeneratorTest do
  use ExUnit.Case, async: true

  alias AshClickhouse.MigrationGenerator
  alias AshClickhouse.Test.Elsewhere.EventsByDayMv, as: EventsByDayElsewhere
  alias AshClickhouse.Test.Elsewhere.TableNamed
  alias AshClickhouse.Test.Migration.Event
  alias AshClickhouse.Test.Migration.EventCount
  alias AshClickhouse.Test.Migration.EventsByDayMv
  alias AshClickhouse.Test.Migration.RawSelect
  alias AshClickhouse.Test.Resource.Pageview
  alias AshClickhouse.Test.Resource.Types.Origin
  alias AshClickhouse.TestRepo
  alias AshClickhouse.Type.ChString

  defp snapshot(columns, overrides \\ %{}) do
    Map.merge(
      %{
        "table" => "events",
        "engine" => "MergeTree()",
        "options" => "order by id",
        "materialized_view" => nil,
        "columns" => Enum.map(columns, fn {name, type} -> %{"name" => name, "type" => type} end)
      },
      overrides
    )
  end

  defp view(overrides \\ %{}) do
    snapshot([{"day", "Date"}, {"events", "UInt64"}], %{
      "table" => "events_by_day_mv",
      "materialized_view" =>
        Map.merge(
          %{"source" => "events", "to" => "events_by_day", "select" => "SELECT 1"},
          overrides
        )
    })
  end

  describe "snapshot/1" do
    test "reads the table, engine, options and column types off the resource" do
      assert %{
               "table" => "events",
               "engine" => "MergeTree()",
               "options" => "order by id",
               "materialized_view" => nil,
               "columns" => [
                 %{"name" => "id", "type" => "UUID"},
                 %{"name" => "name", "type" => "String"},
                 %{"name" => "amount", "type" => "UInt32"},
                 %{"name" => "at", "type" => "DateTime64(6)"}
               ]
             } = MigrationGenerator.snapshot(Event)
    end

    test "a view records its source, destination and the SELECT its query rendered" do
      assert %{
               "materialized_view" => %{
                 "source" => "events",
                 "to" => "events_by_day",
                 "select" => select
               }
             } = MigrationGenerator.snapshot(EventsByDayMv)

      assert select =~ ~s|AS "day"|
      assert select =~ ~s|FROM "events"|
    end

    test "a view owning its storage keeps its engine and has no destination" do
      assert %{
               "engine" => "SummingMergeTree()",
               "options" => "order by name",
               "materialized_view" => %{"to" => nil}
             } = MigrationGenerator.snapshot(EventCount)
    end

    test "a view may write into another domain's table, named by its resource" do
      assert %{"materialized_view" => %{"source" => "events", "to" => "events_by_day"}} =
               MigrationGenerator.snapshot(EventsByDayElsewhere)
    end

    test "a bare table name is looked up in the view's own domain only" do
      assert_raise RuntimeError,
                   ~r/writes into events_by_day, which no resource in AshClickhouse.Test.Elsewhere.Domain declares/,
                   fn -> MigrationGenerator.snapshot(TableNamed) end
    end

    test "a raw select is recorded as written" do
      assert %{"materialized_view" => %{"select" => select}} =
               MigrationGenerator.snapshot(RawSelect)

      assert select == "SELECT toDate(at) AS day, count() AS events FROM events GROUP BY day"
    end

    test "round-trips through JSON unchanged" do
      for resource <- [Event, EventsByDayMv, EventCount, RawSelect] do
        snapshot = MigrationGenerator.snapshot(resource)

        assert snapshot == snapshot |> Jason.encode!() |> Jason.decode!()
      end
    end
  end

  describe "column_type/2" do
    test "encodes the storage type" do
      assert MigrationGenerator.column_type(ChString, nullable?: true) == "Nullable(String)"
    end

    test "takes a storage type that is already a ClickHouse type as it is" do
      assert MigrationGenerator.column_type(Origin, []) ==
               "JSON(type LowCardinality(String), `value.code` String, `value.url` String)"
    end

    test "wraps an array's item type, constraints and all" do
      assert MigrationGenerator.column_type({:array, ChString}, items: [nullable?: true]) ==
               "Array(Nullable(String))"
    end

    test "refuses array items whose storage type ch could not name in an insert" do
      assert_raise RuntimeError,
                   ~r/cannot store its items as JSON\(type LowCardinality\(String\), `value.code` String, `value.url` String\)/,
                   fn ->
                     MigrationGenerator.column_type({:array, Origin}, [])
                   end
    end

    test "names typed paths in the snapshot, where the sorting key may name them" do
      assert %{
               "options" => "order by (site, visitor.user.id, at)",
               "columns" => [
                 %{"name" => "id", "type" => "UUID"},
                 %{"name" => "site", "type" => "String"},
                 %{
                   "name" => "visitor",
                   "type" =>
                     "JSON(`user.id` String, `user.plan` Nullable(String), `user.visits` UInt32)"
                 },
                 %{"name" => "at", "type" => "DateTime64(6)"}
               ]
             } = MigrationGenerator.snapshot(Pageview)
    end
  end

  describe "statements/3" do
    test "a resource with no snapshot creates its table and drops it on rollback" do
      new = %{"events" => snapshot([{"id", "UUID"}, {"name", "String"}])}

      assert {[up], [down]} = MigrationGenerator.statements(new, %{}, MapSet.new())
      assert up == "CREATE TABLE events (id UUID, name String) ENGINE = MergeTree() order by id"
      assert down == "DROP TABLE events"
    end

    test "an added attribute becomes ADD COLUMN" do
      old = %{"events" => snapshot([{"id", "UUID"}])}
      new = %{"events" => snapshot([{"id", "UUID"}, {"amount", "UInt32"}])}

      assert {["ALTER TABLE events ADD COLUMN amount UInt32"],
              ["ALTER TABLE events DROP COLUMN amount"]} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a removed attribute becomes DROP COLUMN, restored with its old type" do
      old = %{"events" => snapshot([{"id", "UUID"}, {"amount", "UInt32"}])}
      new = %{"events" => snapshot([{"id", "UUID"}])}

      assert {["ALTER TABLE events DROP COLUMN amount"],
              ["ALTER TABLE events ADD COLUMN amount UInt32"]} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a changed type becomes MODIFY COLUMN both ways" do
      old = %{"events" => snapshot([{"amount", "UInt32"}])}
      new = %{"events" => snapshot([{"amount", "UInt64"}])}

      assert {["ALTER TABLE events MODIFY COLUMN amount UInt64"],
              ["ALTER TABLE events MODIFY COLUMN amount UInt32"]} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "an unchanged resource generates nothing" do
      snapshots = %{"events" => snapshot([{"id", "UUID"}])}

      assert {[], []} = MigrationGenerator.statements(snapshots, snapshots, MapSet.new())
    end

    test "a snapshot with no resource is left alone rather than dropped" do
      old = %{"events" => snapshot([{"id", "UUID"}])}

      assert {[], []} = MigrationGenerator.statements(%{}, old, MapSet.new())
    end

    test "a droppable snapshot with no resource drops the table" do
      old = %{"events" => snapshot([{"id", "UUID"}])}

      assert {["DROP TABLE events"], [create]} =
               MigrationGenerator.statements(%{}, old, MapSet.new(["events"]))

      assert create =~ "CREATE TABLE events"
    end

    test "retyping a column named in the sorting key raises" do
      old = %{"events" => snapshot([{"id", "UUID"}])}
      new = %{"events" => snapshot([{"id", "String"}])}

      assert_raise RuntimeError, ~r/id cannot be retyped/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "retyping a JSON column whose path the sorting key names raises" do
      new = %{"pageviews" => MigrationGenerator.snapshot(Pageview)}

      old =
        update_in(new["pageviews"]["columns"], fn columns ->
          Enum.map(columns, fn
            %{"name" => "visitor"} = column -> %{column | "type" => "JSON(`user.id` String)"}
            column -> column
          end)
        end)

      assert_raise RuntimeError, ~r/visitor cannot be retyped/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "dropping a column named in the sorting key raises" do
      old = %{"events" => snapshot([{"id", "UUID"}, {"name", "String"}])}
      new = %{"events" => snapshot([{"name", "String"}])}

      assert_raise RuntimeError, ~r/id cannot be dropped/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "a table declaring no options can still have a column dropped" do
      old = %{"events" => snapshot([{"a", "String"}, {"b", "String"}], %{"options" => []})}
      new = %{"events" => snapshot([{"a", "String"}], %{"options" => []})}

      assert {["ALTER TABLE events DROP COLUMN b"], _} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a column merely sharing a prefix with the sorting key is not refused" do
      old = %{"events" => snapshot([{"id", "UUID"}, {"identity", "String"}])}
      new = %{"events" => snapshot([{"id", "UUID"}, {"identity", "UInt8"}])}

      assert {["ALTER TABLE events MODIFY COLUMN identity UInt8"], _} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a changed sorting key raises rather than emitting an ALTER ClickHouse rejects" do
      old = %{"events" => snapshot([{"id", "UUID"}])}
      new = %{"events" => snapshot([{"id", "UUID"}], %{"options" => "order by name"})}

      assert_raise RuntimeError, ~r/cannot ALTER the engine or sorting key/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "changed settings become one ALTER, undone the other way" do
      old =
        %{
          "events" =>
            snapshot([{"id", "UUID"}], %{
              "options" =>
                "order by id SETTINGS merge_with_ttl_timeout = 14400, ttl_only_drop_parts = 1"
            })
        }

      new =
        %{
          "events" =>
            snapshot([{"id", "UUID"}], %{
              "options" =>
                "order by id settings merge_with_ttl_timeout = 3600, non_replicated_deduplication_window = 1000"
            })
        }

      assert MigrationGenerator.statements(new, old, MapSet.new()) ==
               {[
                  "ALTER TABLE events (MODIFY SETTING merge_with_ttl_timeout = 3600, non_replicated_deduplication_window = 1000), (RESET SETTING ttl_only_drop_parts)"
                ],
                [
                  "ALTER TABLE events (MODIFY SETTING merge_with_ttl_timeout = 14400, ttl_only_drop_parts = 1), (RESET SETTING non_replicated_deduplication_window)"
                ]}
    end

    test "the settings apply on ClickHouse ahead of the columns, and undo there" do
      old =
        snapshot([{"id", "UInt8"}], %{
          "table" => "settings_applied",
          "options" =>
            "order by id settings cleanup_delay_period = 30, max_cleanup_delay_period = 300, ttl_only_drop_parts = 1"
        })

      new =
        snapshot([{"id", "UInt8"}, {"amount", "UInt32"}], %{
          "table" => "settings_applied",
          "options" =>
            "order by id settings cleanup_delay_period = 600, max_cleanup_delay_period = 900"
        })

      definition = fn ->
        TestRepo.query!(
          "SELECT create_table_query FROM system.tables WHERE database = currentDatabase() AND name = 'settings_applied'"
        ).rows
      end

      on_exit(fn -> TestRepo.query!("DROP TABLE IF EXISTS settings_applied") end)
      TestRepo.query!(MigrationGenerator.create_sql(old))

      {up, down} =
        MigrationGenerator.statements(
          %{"settings_applied" => new},
          %{"settings_applied" => old},
          MapSet.new()
        )

      assert [
               "ALTER TABLE settings_applied (MODIFY SETTING" <> _,
               "ALTER TABLE settings_applied ADD COLUMN amount UInt32"
             ] = up

      Enum.each(up, &TestRepo.query!/1)
      assert [[applied]] = definition.()
      assert applied =~ "(`id` UInt8, `amount` UInt32)"
      assert applied =~ "cleanup_delay_period = 600, max_cleanup_delay_period = 900"
      refute applied =~ "ttl_only_drop_parts"

      Enum.each(down, &TestRepo.query!/1)
      assert [[undone]] = definition.()
      refute undone =~ "amount"
      assert undone =~ "cleanup_delay_period = 30, max_cleanup_delay_period = 300"
      assert undone =~ "ttl_only_drop_parts = 1"
    end

    test "every setting ClickHouse fixes when it creates the table raises, changed or reset" do
      %{rows: [[fixed]]} =
        TestRepo.query!("SELECT groupArray(name) FROM system.merge_tree_settings WHERE readonly")

      assert "index_granularity" in fixed

      for name <- fixed, options <- ["order by id settings #{name} = 0", "order by id"] do
        old =
          %{
            "events" =>
              snapshot([{"id", "UUID"}], %{"options" => "order by id settings #{name} = 1"})
          }

        new = %{"events" => snapshot([{"id", "UUID"}], %{"options" => options})}

        assert_raise RuntimeError, ~r/#{name} cannot change on events/, fn ->
          MigrationGenerator.statements(new, old, MapSet.new())
        end
      end
    end

    test "settings are read outside quotes and parentheses, whatever those hold" do
      options =
        "order by (`settings`) settings auto_statistics_types = 'minmax, uniq', disk = disk(type = local, path = '/a/')"

      old = %{"events" => snapshot([{"settings", "UUID"}], %{"options" => options})}

      changed =
        put_in(
          old["events"]["options"],
          "order by (`settings`) settings auto_statistics_types = 'minmax, uniq, tdigest', disk = disk(type = local, path = '/a/')"
        )

      assert {[
                "ALTER TABLE events (MODIFY SETTING auto_statistics_types = 'minmax, uniq, tdigest')"
              ], _down} = MigrationGenerator.statements(changed, old, MapSet.new())

      moved =
        put_in(
          old["events"]["options"],
          "order by (`settings`) settings auto_statistics_types = 'minmax, uniq', disk = disk(type = local, path = '/b/')"
        )

      assert_raise RuntimeError, ~r/disk cannot change on events/, fn ->
        MigrationGenerator.statements(moved, old, MapSet.new())
      end
    end

    test "options left as they were are not parsed, whatever they hold" do
      options = "order by id settings ttl_only_drop_parts = 1 /* on, deliberately */"
      old = %{"events" => snapshot([{"id", "UUID"}], %{"options" => options})}

      new =
        %{"events" => snapshot([{"id", "UUID"}, {"amount", "UInt32"}], %{"options" => options})}

      assert {["ALTER TABLE events ADD COLUMN amount UInt32"], _down} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a storage policy or disk raises, as ClickHouse could not take it back" do
      old =
        %{
          "events" =>
            snapshot([{"id", "UUID"}], %{
              "options" => "order by id settings storage_policy = 'small'"
            })
        }

      new = put_in(old["events"]["options"], "order by id settings storage_policy = 'large'")

      assert_raise RuntimeError, ~r/storage_policy cannot change on events/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "table_readonly changes alone, as no column can change on a read-only table" do
      old = %{"events" => snapshot([{"id", "UUID"}], %{"options" => "order by id"})}
      locked = put_in(old["events"]["options"], "order by id settings table_readonly = 1")

      assert {["ALTER TABLE events (MODIFY SETTING table_readonly = 1)"], _down} =
               MigrationGenerator.statements(locked, old, MapSet.new())

      for {new, old} <- [{locked, old}, {old, locked}] do
        new =
          update_in(
            new["events"]["columns"],
            &(&1 ++ [%{"name" => "amount", "type" => "UInt32"}])
          )

        assert_raise RuntimeError,
                     ~r/table_readonly changes on events along with its columns/,
                     fn ->
                       MigrationGenerator.statements(new, old, MapSet.new())
                     end
      end
    end

    test "a comment after the settings is no setting, and changing it raises" do
      old =
        %{
          "events" =>
            snapshot([{"id", "UUID"}], %{
              "options" => "order by id settings ttl_only_drop_parts = 1 comment 'it''s a'"
            })
        }

      changed = fn options -> put_in(old["events"]["options"], options) end

      assert {["ALTER TABLE events (MODIFY SETTING ttl_only_drop_parts = 0)"], _down} =
               MigrationGenerator.statements(
                 changed.("order by id settings ttl_only_drop_parts = 0 comment 'it''s a'"),
                 old,
                 MapSet.new()
               )

      assert_raise RuntimeError, ~r/cannot ALTER the engine or sorting key/, fn ->
        MigrationGenerator.statements(
          changed.("order by id settings ttl_only_drop_parts = 1 comment 'b'"),
          old,
          MapSet.new()
        )
      end

      bare = changed.("order by id comment 'it''s a'")

      assert {["ALTER TABLE events (MODIFY SETTING ttl_only_drop_parts = 1)"],
              ["ALTER TABLE events (RESET SETTING ttl_only_drop_parts)"]} =
               MigrationGenerator.statements(old, bare, MapSet.new())
    end

    test "the settings of an engine outside the MergeTree family raise" do
      old =
        %{
          "events" =>
            snapshot([{"id", "UInt8"}], %{
              "engine" => "Set",
              "options" => "settings persistent = 1"
            })
        }

      new = put_in(old["events"]["options"], "settings persistent = 0")

      assert_raise RuntimeError, ~r/cannot ALTER the engine or sorting key/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "a setting named with backquotes is the same setting" do
      old = %{
        "events" =>
          snapshot([{"id", "UUID"}], %{
            "options" => "order by id settings ttl_only_drop_parts = 1"
          })
      }

      new =
        %{
          "events" =>
            snapshot([{"id", "UUID"}], %{
              "options" => "order by id settings `ttl_only_drop_parts` = 1"
            })
        }

      assert {[], []} = MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "settings added to a table that had none become MODIFY SETTING" do
      old = %{"events" => snapshot([{"id", "UUID"}])}

      new = %{
        "events" =>
          snapshot([{"id", "UUID"}], %{
            "options" => "order by id settings non_replicated_deduplication_window = 1000"
          })
      }

      assert {["ALTER TABLE events (MODIFY SETTING non_replicated_deduplication_window = 1000)"],
              ["ALTER TABLE events (RESET SETTING non_replicated_deduplication_window)"]} =
               MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "a sorting key changed along with the settings still raises" do
      old = %{"events" => snapshot([{"id", "UUID"}])}

      new = %{
        "events" => snapshot([{"id", "UUID"}], %{"options" => "order by name settings a = 1"})
      }

      assert_raise RuntimeError, ~r/cannot ALTER the engine or sorting key/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "a changed engine raises for the same reason" do
      old = %{"events" => snapshot([{"id", "UUID"}])}
      new = %{"events" => snapshot([{"id", "UUID"}], %{"engine" => "ReplacingMergeTree()"})}

      assert_raise RuntimeError, ~r/cannot ALTER the engine or sorting key/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end
  end

  describe "normalize/1" do
    test "a snapshot written before views were supported reads back as a table" do
      assert %{"materialized_view" => nil} =
               MigrationGenerator.normalize(%{"table" => "events", "columns" => []})
    end
  end

  describe "statements/3 with materialized views" do
    test "a view with a destination is created against it and dropped as a view" do
      assert {[up], [down]} =
               MigrationGenerator.statements(%{"events_by_day_mv" => view()}, %{}, MapSet.new())

      assert up == "CREATE MATERIALIZED VIEW events_by_day_mv TO events_by_day AS SELECT 1"
      assert down == "DROP VIEW events_by_day_mv"
    end

    test "a view owning its storage carries the engine and options instead" do
      owning = view(%{"to" => nil})

      assert {[up], _} =
               MigrationGenerator.statements(%{"events_by_day_mv" => owning}, %{}, MapSet.new())

      assert up ==
               "CREATE MATERIALIZED VIEW events_by_day_mv ENGINE = MergeTree() order by id AS SELECT 1"
    end

    test "a changed select redefines the view by dropping and recreating it" do
      old = %{"events_by_day_mv" => view()}
      new = %{"events_by_day_mv" => view(%{"select" => "SELECT 2"})}

      assert {["DROP VIEW events_by_day_mv", create_new],
              ["DROP VIEW events_by_day_mv", create_old]} =
               MigrationGenerator.statements(new, old, MapSet.new())

      assert create_new =~ "AS SELECT 2"
      assert create_old =~ "AS SELECT 1"
    end

    test "attributes changing without the definition leaves the view alone" do
      old = %{"events_by_day_mv" => view()}
      new = %{"events_by_day_mv" => Map.put(view(), "columns", [])}

      assert {[], []} = MigrationGenerator.statements(new, old, MapSet.new())
    end

    test "redefining a view that owns its storage raises rather than discarding it" do
      old = %{"events_by_day_mv" => view(%{"to" => nil})}
      new = %{"events_by_day_mv" => view(%{"to" => nil, "select" => "SELECT 2"})}

      assert_raise RuntimeError, ~r/owns the data it has accumulated/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "turning a table into a view raises" do
      old = %{"events" => snapshot([{"id", "UUID"}])}
      new = %{"events" => Map.put(view(), "table", "events")}

      assert_raise RuntimeError, ~r/changed between a table and a materialized view/, fn ->
        MigrationGenerator.statements(new, old, MapSet.new())
      end
    end

    test "a view is created after every table and dropped before every one" do
      new = %{"events_by_day_mv" => view(), "events" => snapshot([{"id", "UUID"}])}

      assert {[create_table, create_view], [drop_view, drop_table]} =
               MigrationGenerator.statements(new, %{}, MapSet.new())

      assert create_table =~ "CREATE TABLE events"
      assert create_view =~ "CREATE MATERIALIZED VIEW"
      assert drop_view == "DROP VIEW events_by_day_mv"
      assert drop_table == "DROP TABLE events"
    end

    test "dropping a view and its destination orders the view first, and reverses" do
      old = %{
        "events_by_day" => snapshot([{"day", "Date"}], %{"table" => "events_by_day"}),
        "events_by_day_mv" => view()
      }

      droppable = MapSet.new(["events_by_day", "events_by_day_mv"])

      assert {["DROP VIEW events_by_day_mv", "DROP TABLE events_by_day"],
              [create_table, create_view]} = MigrationGenerator.statements(%{}, old, droppable)

      assert create_table =~ "CREATE TABLE events_by_day"
      assert create_view =~ "CREATE MATERIALIZED VIEW events_by_day_mv"
    end
  end
end
