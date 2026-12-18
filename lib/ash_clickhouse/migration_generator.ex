defmodule AshClickhouse.MigrationGenerator do
  @moduledoc """
  Generates ClickHouse migrations by diffing resources against snapshots.

  Reached through `mix ash.codegen`, or
  `mix ash_clickhouse.generate_migrations` on its own, which documents the
  flags. Modelled on `AshPostgres.MigrationGenerator`, so a migration is named,
  numbered and developed against in the same way; this module is the diffing
  itself, and the changes it refuses.

  Column types come from each attribute's ClickHouse storage type, so a
  resource is the single source of truth for its table; see `column_type/2`.

  A snapshot is the JSON-encodable shape of one table or materialized view,
  written to `priv/resource_snapshots/<repo>/<table>/<timestamp>.json` once a
  migration
  for it is generated. A directory per table rather than a single file means
  two branches can each add a snapshot without colliding, and undoing a
  generation is deleting its migration and its newest snapshot. It records the
  domain that owned the resource, which is what lets a later run tell a
  resource that was deleted from one that is merely outside the run's
  `--domains` scope.

  ClickHouse cannot `ALTER` a table's engine or sorting key, nor drop or retype
  a column the sorting key names, so those changes raise rather than emitting a
  migration that would fail halfway through with no transaction to undo it.
  Only the `SETTINGS` of a `MergeTree`-family table change in place, read, once
  the options changed at all, outside quotes and parentheses and up to a closing
  `COMMENT`: one `ALTER` modifies and resets them together, which ClickHouse
  checks as a whole, ahead of that table's column statements, so a setting it
  refuses fails before the table changes. A query-level setting given to the
  `CREATE`, such as `allow_suspicious_low_cardinality_types`, is no table setting
  and fails that way. These raise instead: a setting ClickHouse fixes when it
  creates the table, as `MergeTreeSettings::isReadonlySetting` lists them;
  `storage_policy` and `disk`, which may only gain disks, so a rollback could not
  restore them; and `table_readonly` changed along with columns, which a
  read-only table refuses. Key
  columns are recognised by word match against the options string rather than by
  parsing `ORDER BY`, so a column named anywhere in the options counts as one.

  Statements are ordered by direction rather than by kind: views are dropped
  before tables and created after them, so a view is never created before the
  table it reads nor left behind when that table goes, in either direction. A
  view reading another view is not ordered — declare them so that the reader's
  `source` comes first, or split them across two migrations.

  A materialized view is redefined by dropping and recreating it, which is only
  free for one with a `to` table, since that table's data is not the view's to
  lose. Redefining a view that owns its storage would discard everything it has
  accumulated, so that raises too.
  """

  alias AshClickhouse.DataLayer.Info

  @fixed_settings ~w(index_granularity index_granularity_bytes enable_mixed_granularity_parts
                     add_minmax_index_for_numeric_columns add_minmax_index_for_string_columns
                     add_minmax_index_for_temporal_columns add_minmax_index_for_block_number_column
                     add_minmax_index_for_block_offset_column table_disk
                     allow_tuple_element_aggregation share_nested_offsets)
  @one_way_settings ~w(storage_policy disk)
  @quoted ~S/'(?:\\.|''|[^'\\])*'|`(?:\\.|``|[^`\\])*`|"(?:\\.|""|[^"\\])*"/

  defstruct snapshot_path: nil,
            migration_path: nil,
            name: nil,
            quiet: false,
            dry_run: false,
            check: false,
            dev: false,
            snapshots_only: false,
            auto_name: false,
            drop_tables: false,
            format: true

  @doc """
  Writes the migrations and snapshots taking the given domains' resources from
  their last snapshot to now.

  Options are the ones `mix ash_clickhouse.generate_migrations` documents.
  Nothing is written for `:check` or `:dry_run`: the first raises
  `Ash.Error.Framework.PendingCodegen` carrying what it would have written, the
  second prints it.
  """
  def generate(domains, opts \\ []) do
    opts = struct(__MODULE__, opts)

    clickhouse =
      domains
      |> List.wrap()
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)
      |> Enum.filter(&(Ash.Resource.Info.data_layer(&1) == AshClickhouse.DataLayer))

    files =
      clickhouse
      |> Enum.group_by(&Info.repo/1)
      |> Enum.sort_by(fn {repo, _resources} -> inspect(repo) end)
      |> Enum.flat_map(fn {repo, resources} ->
        files_for_repo(repo, Enum.filter(resources, &Info.migrate?/1), domains, clickhouse, opts)
      end)

    case files do
      [] ->
        unless opts.quiet do
          Mix.shell().info(
            "No changes detected, so no migrations or snapshots have been created."
          )
        end

        :ok

      files ->
        cond do
          opts.check ->
            raise Ash.Error.Framework.PendingCodegen, diff: files

          opts.dry_run ->
            Mix.shell().info(
              Enum.map_join(files, "\n\n", fn {file, contents} -> "#{file}\n#{contents}" end)
            )

          true ->
            Enum.each(files, fn {file, contents} ->
              Mix.Generator.create_file(file, contents,
                force: true,
                quiet: opts.quiet,
                format_elixir: opts.format and Path.extname(file) == ".exs"
              )
            end)
        end
    end
  end

  @doc "The JSON-encodable shape of the table or view a resource declares."
  def snapshot(resource) do
    %{
      "table" => Info.table(resource),
      "domain" => Atom.to_string(Ash.Resource.Info.domain(resource)),
      "engine" => Info.engine(resource),
      "options" => Info.options(resource),
      "materialized_view" => Info.materialized_view(resource),
      "columns" =>
        resource
        |> Ash.Resource.Info.attributes()
        |> Enum.map(&%{"name" => to_string(&1.name), "type" => column_type(&1)})
    }
  end

  @doc """
  Adds the keys a snapshot written before views were supported lacks.

  Snapshots are read back from disk long after they were written, so every one
  loaded goes through here before it is diffed against a fresh one.
  """
  def normalize(snapshot), do: Map.put_new(snapshot, "materialized_view", nil)

  @doc """
  The `CREATE` statement for a snapshot, used by migrations and tests alike.

  A resource is accepted in place of its snapshot, which is what lets a test
  create its tables from the resources through the very statement a migration
  would carry.
  """
  def create_sql(resource) when is_atom(resource) and not is_nil(resource),
    do: resource |> snapshot() |> create_sql()

  def create_sql(%{"materialized_view" => nil} = snapshot) do
    columns = Enum.map_join(snapshot["columns"], ", ", &"#{&1["name"]} #{&1["type"]}")

    String.trim(
      "CREATE TABLE #{snapshot["table"]} (#{columns}) ENGINE = #{snapshot["engine"]} #{snapshot["options"]}"
    )
  end

  def create_sql(%{"materialized_view" => %{"to" => nil} = view} = snapshot) do
    String.trim(
      "CREATE MATERIALIZED VIEW #{snapshot["table"]} ENGINE = #{snapshot["engine"]} #{snapshot["options"]} AS #{view["select"]}"
    )
  end

  def create_sql(%{"materialized_view" => view} = snapshot) do
    "CREATE MATERIALIZED VIEW #{snapshot["table"]} TO #{view["to"]} AS #{view["select"]}"
  end

  @doc """
  The `{up, down}` statements taking the old snapshots to the new ones.

  `droppable` names the tables this run is authoritative over: a snapshot with
  no matching resource is dropped when its table is in that set and left
  untouched otherwise, so narrowing a run with `--domains` cannot destroy the
  tables it did not look at.
  """
  def statements(new, old, droppable) do
    new
    |> Map.keys()
    |> Enum.concat(Map.keys(old))
    |> Enum.uniq()
    |> Enum.map(&{Map.get(new, &1), Map.get(old, &1), &1 in droppable})
    |> Enum.sort_by(&order/1)
    |> Enum.map(fn {new, old, droppable?} -> table_statements(new, old, droppable?) end)
    |> combine()
  end

  defp order({nil, old, _droppable?}), do: if(view?(old), do: 0, else: 1)
  defp order({new, _old, _droppable?}), do: if(view?(new), do: 3, else: 2)

  defp view?(%{"materialized_view" => view}), do: not is_nil(view)
  defp view?(nil), do: false

  defp files_for_repo(repo, resources, domains, clickhouse, opts) do
    migration_path = migration_path(opts, repo)
    snapshot_path = snapshot_path(opts, repo)

    resolve_dev_migrations!(migration_path, snapshot_path, repo, opts)

    new = Map.new(resources, &{Info.table(&1), snapshot(&1)})
    old = read_snapshots(snapshot_path)

    orphans = orphans(old, domains, clickhouse)
    droppable = if opts.drop_tables, do: orphans, else: MapSet.new()

    report_orphans(orphans, opts)

    snapshot_files =
      if Map.take(old, Map.keys(new)) == new do
        []
      else
        Enum.map(new, fn {table, snapshot} ->
          {Path.join([snapshot_path, table, "#{timestamp()}#{dev_suffix(opts)}.json"]),
           Jason.encode!(snapshot, pretty: true)}
        end)
      end

    case statements(new, old, droppable) do
      {[], []} ->
        snapshot_files

      {up, down} ->
        remove_orphan_snapshots(snapshot_path, droppable, opts)

        if opts.snapshots_only do
          snapshot_files
        else
          [migration_file(repo, migration_path, up, down, opts) | snapshot_files]
        end
    end
  end

  defp migration_file(repo, migration_path, up, down, opts) do
    require_name!(opts)

    name = opts.name || "migrate_resources#{next_count(migration_path)}"
    file = Path.join(migration_path, "#{timestamp()}_#{name}#{dev_suffix(opts)}.exs")
    module = Module.concat([repo, Migrations, Macro.camelize(name)])

    contents = """
    defmodule #{inspect(module)} do
      @moduledoc \"\"\"
      Updates resources based on their most recent snapshots.

      This file was autogenerated with `mix ash_clickhouse.generate_migrations`
      \"\"\"

      use Ecto.Migration

      def up do
    #{Enum.map_join(up, "\n", &"    execute(#{inspect(&1)})")}
      end

      def down do
    #{Enum.map_join(down, "\n", &"    execute(#{inspect(&1)})")}
      end
    end
    """

    {file, contents}
  end

  defp require_name!(opts) do
    if !opts.name && !opts.dry_run && !opts.check && !opts.snapshots_only && !opts.dev &&
         !opts.auto_name do
      raise """
      Name must be provided when generating migrations, unless `--dry-run` or `--check` or `--dev` is also provided.

      Please provide a name. for example:

          mix ash_clickhouse.generate_migrations <name> ...args
      """
    end

    :ok
  end

  defp next_count(migration_path) do
    migration_path
    |> Path.join("*_migrate_resources*")
    |> Path.wildcard()
    |> Enum.map(fn path ->
      path
      |> Path.basename()
      |> String.split("_migrate_resources", parts: 2)
      |> Enum.at(1)
      |> Integer.parse()
      |> case do
        {integer, _} -> integer
        _ -> 0
      end
    end)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp dev_suffix(%{dev: true}), do: "_dev"
  defp dev_suffix(_opts), do: ""

  defp read_snapshots(snapshot_path) do
    snapshot_path
    |> Path.join("*")
    |> Path.wildcard()
    |> Enum.filter(&File.dir?/1)
    |> Enum.flat_map(fn dir ->
      dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.max(fn -> nil end)
      |> case do
        nil -> []
        file -> [{Path.basename(dir), file |> File.read!() |> Jason.decode!() |> normalize()}]
      end
    end)
    |> Map.new()
  end

  defp remove_orphan_snapshots(snapshot_path, droppable, opts) do
    unless opts.dry_run or opts.check do
      Enum.each(droppable, &File.rm_rf!(Path.join(snapshot_path, &1)))
    end
  end

  defp orphans(old, domains, clickhouse) do
    owned = MapSet.new(List.wrap(domains), &Atom.to_string/1)
    claimed = MapSet.new(clickhouse, &Info.table/1)

    for {table, snapshot} <- old,
        snapshot["domain"] in owned,
        table not in claimed,
        into: MapSet.new(),
        do: table
  end

  defp report_orphans(orphans, opts) do
    if not opts.drop_tables and not opts.quiet and not Enum.empty?(orphans) do
      Mix.shell().info("""
      No resource claims these tables any more:

      #{Enum.map_join(orphans, "\n", &"  * #{&1}")}

      Renaming a resource's `table` looks exactly like deleting it, so nothing
      is dropped without --drop-tables. Pass it once the data really is
      disposable, or hand-write the rename.
      """)
    end
  end

  defp resolve_dev_migrations!(migration_path, snapshot_path, repo, opts) do
    dev_migrations = dev_migrations(migration_path)

    cond do
      dev_migrations == [] or opts.dev ->
        :ok

      opts.check ->
        Mix.raise("""
        Codegen check failed.

        You have migrations remaining that were generated with the --dev flag:

        #{Enum.map_join(dev_migrations, "\n", &"  * #{Path.basename(&1)}")}

        Run `mix ash.codegen <name>` to replace them with a named migration.
        """)

      opts.dry_run ->
        :ok

      true ->
        roll_back_dev_migrations(dev_migrations, repo)
        remove_dev_snapshots(snapshot_path)
    end
  end

  defp dev_migrations(migration_path) do
    migration_path
    |> Path.join("*_dev.exs")
    |> Path.wildcard()
  end

  defp remove_dev_snapshots(snapshot_path) do
    snapshot_path
    |> Path.join("*/*_dev.json")
    |> Path.wildcard()
    |> Enum.each(&File.rm!/1)
  end

  defp roll_back_dev_migrations(dev_migrations, repo) do
    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, fn repo ->
        AshClickhouse.Mix.Helpers.ensure_deletable_schema_migrations!(repo, nil)

        {repo, query, query_opts} =
          Ecto.Migration.SchemaMigration.versions(repo, repo.config(), nil)

        applied = repo.all(query, query_opts)

        dev_migrations
        |> Enum.map(&migration_module!/1)
        |> Enum.sort()
        |> Enum.reverse()
        |> Enum.filter(fn {version, _module} -> version in applied end)
        |> Enum.each(fn {version, module} ->
          Ecto.Migration.Runner.run(repo, [], version, module, :forward, :down, :down, all: true)
          Ecto.Migration.SchemaMigration.down(repo, repo.config(), version, [])
        end)
      end)

    Enum.each(dev_migrations, &File.rm!/1)
  end

  defp migration_module!(file) do
    {version, "_" <> _name} = file |> Path.basename() |> Path.rootname() |> Integer.parse()

    module =
      file
      |> Code.compile_file()
      |> Enum.map(&elem(&1, 0))
      |> Enum.find(&function_exported?(&1, :__migration__, 0))

    unless module do
      raise Ecto.MigrationError, "file #{Path.relative_to_cwd(file)} does not define a migration"
    end

    {version, module}
  end

  defp migration_path(%{migration_path: path}, _repo) when not is_nil(path), do: path

  defp migration_path(_opts, repo),
    do: Path.join(AshClickhouse.Mix.Helpers.source_repo_priv(repo), "migrations")

  defp snapshot_path(%{snapshot_path: path}, _repo) when not is_nil(path), do: path

  defp snapshot_path(_opts, repo) do
    config = repo.config()
    app = Keyword.fetch!(config, :otp_app)

    Path.join([
      Mix.Project.deps_paths()[app] || File.cwd!(),
      "priv/resource_snapshots",
      repo |> Module.split() |> List.last() |> Macro.underscore()
    ])
  end

  defp timestamp, do: Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S")

  defp table_statements(new, nil, _droppable?), do: {[create_sql(new)], [drop_sql(new)]}

  defp table_statements(nil, old, true), do: {[drop_sql(old)], [create_sql(old)]}

  defp table_statements(nil, _old, false), do: {[], []}

  defp table_statements(
         %{"materialized_view" => nil} = new,
         %{"materialized_view" => nil} = old,
         _droppable?
       ) do
    table = new["table"]

    {{new_key, new_settings}, {old_key, old_settings}} =
      if new["options"] == old["options"],
        do: {{nil, %{}}, {nil, %{}}},
        else: {split_settings(new["options"]), split_settings(old["options"])}

    if new["engine"] != old["engine"] or new_key != old_key or
         (new_settings != old_settings and not (new["engine"] =~ ~r/^\w*MergeTree\b/)) do
      raise """
      ClickHouse cannot ALTER the engine or sorting key of #{table}, nor anything
      else in its options but the SETTINGS of a MergeTree engine.

      engine:  #{old["engine"]} -> #{new["engine"]}
      options: #{old["options"]} -> #{new["options"]}

      Recreating the table is a data migration, so write it by hand rather than
      generating it.
      """
    end

    case for(
           name <- @fixed_settings ++ @one_way_settings,
           new_settings[name] != old_settings[name],
           do: name
         ) do
      [] ->
        :ok

      refused ->
        raise """
        #{Enum.join(refused, ", ")} cannot change on #{table} in a generated migration:
        ClickHouse fixes some settings when it creates a table, and lets a storage
        policy or disk only gain disks, so a rollback could not restore it.

        Recreating the table or moving its data is a data migration, so write it by
        hand rather than generating it.
        """
    end

    new_columns = Map.new(new["columns"], &{&1["name"], &1["type"]})
    old_columns = Map.new(old["columns"], &{&1["name"], &1["type"]})

    {up, down} =
      new_columns
      |> Map.keys()
      |> Enum.concat(Map.keys(old_columns))
      |> Enum.uniq()
      |> Enum.map(
        &column_statements(
          table,
          new["options"],
          &1,
          Map.get(new_columns, &1),
          Map.get(old_columns, &1)
        )
      )
      |> combine()

    if up != [] and new_settings["table_readonly"] != old_settings["table_readonly"] do
      raise """
      table_readonly changes on #{table} along with its columns, but ClickHouse
      changes no column of a read-only table. Change them in separate migrations.
      """
    end

    {settings_sql(table, new_settings, old_settings) ++ up,
     settings_sql(table, old_settings, new_settings) ++ down}
  end

  defp table_statements(
         %{"materialized_view" => new_view} = new,
         %{"materialized_view" => old_view} = old,
         _droppable?
       )
       when is_map(new_view) and is_map(old_view) do
    cond do
      definition(new) == definition(old) ->
        {[], []}

      is_nil(new_view["to"]) or is_nil(old_view["to"]) ->
        raise """
        #{new["table"]} owns the data it has accumulated, and redefining a
        materialized view means dropping and recreating it, which would discard
        that data.

        Write the migration by hand, or give the view a `to` table so that its
        data outlives its definition.
        """

      true ->
        {[drop_sql(new), create_sql(new)], [drop_sql(old), create_sql(old)]}
    end
  end

  defp table_statements(%{"table" => table}, _old, _droppable?) do
    raise """
    #{table} changed between a table and a materialized view. The two are
    dropped and created differently and share no data, so switching is a data
    migration — write it by hand.
    """
  end

  defp definition(snapshot), do: Map.take(snapshot, ["engine", "options", "materialized_view"])

  defp split_settings(options) do
    options = to_string(options)

    case Regex.run(
           ~r/^((?:#{@quoted}|[^'`"])*?)\bsettings\s+((?:`[^`]*`|\w+)\s*=(?:#{@quoted}|[^'`"])*?)((?:\s+comment\s+'(?:\\.|''|[^'\\])*')?)\s*$/is,
           options,
           capture: :all_but_first
         ) do
      nil ->
        {String.trim(options), %{}}

      [key, settings, comment] ->
        {String.trim(String.trim(key) <> " " <> String.trim(comment)),
         ~r/(?:#{@quoted}|(\((?:#{@quoted}|[^()'`"]|(?1))*\))|[^'`",()])+/
         |> Regex.scan(settings, capture: :first)
         |> Map.new(fn [setting] ->
           [name, value] = String.split(setting, "=", parts: 2)
           {name |> String.trim() |> String.trim("`"), String.trim(value)}
         end)}
    end
  end

  defp settings_sql(table, settings, previous) do
    commands =
      for {command, entries} <- [
            MODIFY:
              for({name, value} <- settings, previous[name] != value, do: "#{name} = #{value}"),
            RESET: Map.keys(previous) -- Map.keys(settings)
          ],
          entries != [],
          do: "(#{command} SETTING #{Enum.join(entries, ", ")})"

    if commands == [], do: [], else: ["ALTER TABLE #{table} #{Enum.join(commands, ", ")}"]
  end

  defp drop_sql(%{"materialized_view" => nil} = snapshot), do: "DROP TABLE #{snapshot["table"]}"
  defp drop_sql(snapshot), do: "DROP VIEW #{snapshot["table"]}"

  defp combine(pairs) do
    {Enum.flat_map(pairs, &elem(&1, 0)), pairs |> Enum.reverse() |> Enum.flat_map(&elem(&1, 1))}
  end

  defp column_statements(_table, _options, _column, same, same), do: {[], []}

  defp column_statements(table, _options, column, type, nil) do
    {["ALTER TABLE #{table} ADD COLUMN #{column} #{type}"],
     ["ALTER TABLE #{table} DROP COLUMN #{column}"]}
  end

  defp column_statements(table, options, column, nil, type) do
    refuse_key_column!(table, options, column, "dropped")

    {["ALTER TABLE #{table} DROP COLUMN #{column}"],
     ["ALTER TABLE #{table} ADD COLUMN #{column} #{type}"]}
  end

  defp column_statements(table, options, column, type, was) do
    refuse_key_column!(table, options, column, "retyped")

    {["ALTER TABLE #{table} MODIFY COLUMN #{column} #{type}"],
     ["ALTER TABLE #{table} MODIFY COLUMN #{column} #{was}"]}
  end

  defp refuse_key_column!(table, options, column, change) do
    if Regex.match?(~r/\b#{Regex.escape(column)}\b/, to_string(options)) do
      raise """
      #{table}.#{column} cannot be #{change}: ClickHouse forbids altering a
      column named in the table's sorting key (#{options}).

      Recreating the table is a data migration, so write it by hand rather than
      generating it.
      """
    end
  end

  defp column_type(%{type: type, constraints: constraints}), do: column_type(type, constraints)

  @doc """
  The ClickHouse type a column of `type` is created with, read off its storage
  type. A storage type may hold the ClickHouse type as a string where `ch` has
  no term for it, as `AshClickhouse.Type.ChJSON.storage_type_of/1` does.
  """
  def column_type(type, constraints) do
    case Ash.Type.storage_type(Ash.Type.get_type(type), constraints) do
      {:array, {:parameterized, {Ch, ch_type}}} when is_binary(ch_type) ->
        raise """
        #{inspect(type)} cannot store its items as #{ch_type}: ch writes an
        insert's header from type terms, and has none for that type to put in
        an Array. Give it a column of its own instead.
        """

      {:array, {:parameterized, {Ch, ch_type}}} ->
        "Array(#{encode(ch_type)})"

      {:parameterized, {Ch, ch_type}} ->
        encode(ch_type)
    end
  end

  defp encode(type) when is_binary(type), do: type
  defp encode(type), do: IO.iodata_to_binary(Ch.Types.encode(type))
end
