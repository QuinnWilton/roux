defmodule Roux.RemovalModelTest do
  # A model of inputs that are set, removed and synced away, of sweeps and
  # of restarts from the manifest, against two oracles: fresh evaluation
  # (the answers) and the most a correct incremental run may execute (the
  # minimality bound).
  #
  # The bound: a query that has an entry executes only when something it
  # read at its last execution has moved since. An input moves when it is
  # set to another value, set where there was none, or removed. A query
  # moves when it executes and comes back with another value than its
  # entry held, or had no entry to compare with. So a query that did not
  # read a removed input does not execute, and neither do a reader's
  # dependents when the reader comes back to the value it had.
  #
  # The bound counts moves, not values: a query nobody demanded while its
  # dependency was at another value and back still executes, as a
  # revision-stamped cache must.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Roux.{GC, Input, Memo, QueryLog, Session, Sources}
  alias Roux.Test.{RemovalEntities, RemovalQueries}

  @moduletag :tmp_dir

  # ROUX_MODEL_RUNS=5000 mix test test/roux/removal_model_test.exs for a
  # longer search than the suite's.
  @runs String.to_integer(System.get_env("ROUX_MODEL_RUNS", "300"))

  @keys RemovalQueries.keys()
  @queries Enum.flat_map(@keys, &[{:r_leaf, &1}, {:r_strict, &1}, {:r_file, &1}, {:r_pair, &1}]) ++
             [{:r_pick, :all}, {:r_total, :all}]

  # -- The oracle --------------------------------------------------------------

  defp value(model, {:input, :rsrc, key}), do: Map.fetch(model.src, key)
  defp value(model, {:input, :rsel, :all}), do: Map.fetch(model, :sel)
  defp value(model, {:input, :rfile, key}), do: Map.fetch(model.files, key)
  defp value(model, {:r_leaf, key}), do: div(Map.get(model.src, key, 0), 2)

  defp value(model, {:r_strict, key}) do
    case Map.fetch(model.src, key) do
      {:ok, value} -> {:ok, div(value, 4)}
      :error -> {:error, {:input_not_set, :rsrc, key}}
    end
  end

  defp value(model, {:r_file, key}) do
    case Map.fetch(model.files, key) do
      {:ok, size} -> div(size, 2)
      :error -> :none
    end
  end

  defp value(model, {:r_pair, key}),
    do: min(value(model, {:r_leaf, key}), value(model, {:r_leaf, RemovalQueries.next(key)}))

  defp value(model, {:r_pick, :all}), do: value(model, {:r_leaf, Map.get(model, :sel, :a)})

  defp value(model, {:r_total, :all}) do
    {Enum.sum(for key <- @keys, do: value(model, {:r_pair, key})) > 1,
     value(model, {:r_pick, :all}) > 0,
     Enum.count(@keys, &match?({:ok, _}, value(model, {:r_strict, &1}))),
     Enum.count(@keys, &(value(model, {:r_file, &1}) != :none))}
  end

  # What a query reads, given the inputs.
  defp dependencies(_model, {:r_leaf, key}), do: [{:input, :rsrc, key}]
  defp dependencies(_model, {:r_strict, key}), do: [{:input, :rsrc, key}]
  defp dependencies(_model, {:r_file, key}), do: [{:input, :rfile, key}]

  defp dependencies(_model, {:r_pair, key}),
    do: [{:r_leaf, key}, {:r_leaf, RemovalQueries.next(key)}]

  defp dependencies(model, {:r_pick, :all}),
    do: [{:input, :rsel, :all}, {:r_leaf, Map.get(model, :sel, :a)}]

  defp dependencies(_model, {:r_total, :all}) do
    Enum.map(@keys, &{:r_strict, &1}) ++
      Enum.map(@keys, &{:r_file, &1}) ++ Enum.map(@keys, &{:r_pair, &1}) ++ [{:r_pick, :all}]
  end

  @inputs Enum.flat_map(@keys, &[{:input, :rsrc, &1}, {:input, :rfile, &1}]) ++
            [{:input, :rsel, :all}]

  # How many times each thing a query can read has moved.
  defp stamps(model, query), do: Map.new(dependencies(model, query), &{&1, stamp(model, &1)})
  defp stamp(model, node), do: Map.get(model.moves, node, 0)

  # The inputs an operation moved, counted.
  defp move_inputs(before, model) do
    moved = Enum.filter(@inputs, &(value(before, &1) != value(model, &1)))
    %{model | moves: Enum.reduce(moved, model.moves, &Map.update(&2, &1, 1, fn n -> n + 1 end))}
  end

  # -- Generators --------------------------------------------------------------

  defp operation do
    key = member_of(@keys)

    frequency([
      {4, tuple({constant(:set), key, integer(0..5), member_of([nil, :low, :high])})},
      {3, tuple({constant(:delete), key})},
      {2, tuple({constant(:select), member_of([nil | @keys])})},
      {3, tuple({constant(:write), key, integer(0..5)})},
      {3, tuple({constant(:remove), key})},
      {3, constant(:sweep)},
      {3, constant(:commit)},
      {2, constant(:restart)}
    ])
  end

  # What is asked for after an operation: often nothing, so that edits
  # pile up unvalidated, and often the query that reads all the others.
  defp step do
    wanted = frequency([{4, constant({:r_total, :all})}, {length(@queries), member_of(@queries)}])
    tuple({operation(), list_of(wanted, max_length: 3)})
  end

  # -- The system --------------------------------------------------------------

  defp open(dir, modules) do
    session =
      Session.open(
        modules: modules,
        blob: Path.join(dir, "store"),
        manifest: Path.join(dir, "manifest")
      )

    %{session: session, db: session.db, log: QueryLog.start(session.db)}
  end

  defp close(system) do
    QueryLog.stop(system.log)
    Session.close(system.session)
  end

  defp apply_operation({:set, key, value, durability}, system, model, _dir) do
    opts = if durability, do: [durability: durability], else: []
    Input.set(system.db, :rsrc, key, value, opts)
    {system, put_in(model.src[key], value)}
  end

  defp apply_operation({:delete, key}, system, model, _dir) do
    Input.delete(system.db, :rsrc, key)
    {system, update_in(model.src, &Map.delete(&1, key))}
  end

  defp apply_operation({:select, nil}, system, model, _dir) do
    Input.delete(system.db, :rsel, :all)
    {system, Map.delete(model, :sel)}
  end

  defp apply_operation({:select, key}, system, model, _dir) do
    Input.set(system.db, :rsel, :all, key)
    {system, Map.put(model, :sel, key)}
  end

  defp apply_operation({:write, key, size}, system, model, dir) do
    File.write!(path(dir, key), String.duplicate("x", size))
    sync(system, put_in(model.files[key], size), dir)
  end

  defp apply_operation({:remove, key}, system, model, dir) do
    File.rm(path(dir, key))
    sync(system, update_in(model.files, &Map.delete(&1, key)), dir)
  end

  defp apply_operation(:sweep, system, model, _dir) do
    GC.sweep(system.db)
    {system, model}
  end

  defp apply_operation(:commit, system, model, _dir) do
    {_written, session} = Session.commit(system.session, model.meta)
    {%{system | session: session}, model}
  end

  defp apply_operation(:restart, system, model, dir) do
    modules = system.modules
    # A manifest keeps no derived entry of `:low` durability.
    kept = Enum.reject(entries(system), &(Memo.durability(system.db, &1) == {:ok, :low}))
    {_written, session} = Session.commit(system.session, model.meta)
    close(%{system | session: session})
    system = dir |> open(modules) |> Map.put(:modules, modules)
    Process.put(__MODULE__, system)
    assert system.session.sources == model.meta
    # Every entry kept comes back, the ones an edit left unvalidated
    # among them: the bound then holds of the restored entries as of the
    # live ones.
    assert entries(system) == kept
    {system, model}
  end

  defp entries(system),
    do: Enum.filter(@queries, &(Memo.verification_state(system.db, &1) != :miss))

  defp path(dir, key), do: Path.join(dir, "#{key}.src")

  # The session's sync: a file that is gone is a key removed.
  defp sync(system, model, dir) do
    files = Map.new(Map.keys(model.files), &{&1, path(dir, &1)})
    result = Sources.sync(system.db, :rfile, files, model.meta, hash: &Function.identity/1)
    {system, %{model | meta: result.meta}}
  end

  defp demand(system, model, wanted) do
    had = Map.new(@queries, &{&1, false}) |> Map.merge(Map.new(entries(system), &{&1, true}))
    QueryLog.reset(system.log)

    for {name, key} = query <- wanted do
      assert apply(RemovalQueries, name, [system.db, key]) == value(model, query)
    end

    executed =
      for {name, keys} <- QueryLog.by_query(system.log, :execution), key <- keys, do: {name, key}

    # Each query's own move first: what executed after it read it moved.
    moved = Enum.filter(executed, &(not had[&1] or model.held[&1] != value(model, &1)))
    moves = Enum.reduce(moved, model.moves, &Map.update(&2, &1, 1, fn n -> n + 1 end))
    model = %{model | moves: moves}

    for query <- executed, had[query] do
      read = model.read[query]
      now = Map.new(Map.keys(read), &{&1, stamp(model, &1)})

      assert now != read,
             "#{inspect(query)} executed, and nothing it read has moved: #{inspect(Map.keys(read))}"
    end

    %{
      model
      | read: Map.merge(model.read, Map.new(executed, &{&1, stamps(model, &1)})),
        held: Map.merge(model.held, Map.new(executed, &{&1, value(model, &1)}))
    }
  end

  defp run(steps, dir, modules) do
    dir = Path.join(dir, Integer.to_string(System.unique_integer([:positive])))
    File.mkdir_p!(dir)
    system = dir |> open(modules) |> Map.put(:modules, modules)
    model = %{src: %{}, files: %{}, meta: %{}, moves: %{}, read: %{}, held: %{}}

    # The system of the moment, for the cleanup: a restart replaces it.
    Process.put(__MODULE__, system)

    try do
      Enum.reduce(steps, {system, model}, fn {operation, wanted}, {system, model} ->
        {system, after_operation} = apply_operation(operation, system, model, dir)
        Process.put(__MODULE__, system)
        {system, demand(system, move_inputs(model, after_operation), wanted)}
      end)
    after
      close(Process.get(__MODULE__))
      File.rm_rf!(dir)
    end
  end

  # -- Properties --------------------------------------------------------------

  property "removals, sweeps and restarts answer as fresh evaluation and execute no more than moved",
           %{tmp_dir: dir} do
    check all(steps <- list_of(step(), max_length: 40), max_runs: @runs) do
      run(steps, dir, [RemovalQueries])
    end
  end

  # A database with an entity type validates without reverse dependencies,
  # by revisions and durability levels alone.
  property "the same holds where validation walks without reverse dependencies",
           %{tmp_dir: dir} do
    check all(steps <- list_of(step(), max_length: 40), max_runs: @runs) do
      run(steps, dir, [RemovalQueries, RemovalEntities])
    end
  end
end
