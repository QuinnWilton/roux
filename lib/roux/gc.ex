defmodule Roux.GC do
  @moduledoc """
  Garbage collection of stale memo entries and dead entities.

  Without GC, a long-running server accumulates unbounded dead state in ETS
  tables over hundreds of edits. Elixir's garbage collector handles process
  heap data, but ETS entries persist until explicitly deleted.

  ## Entry points

  - `sweep/1` — periodic sweep deleting zero-refcount entities and orphaned
    memo entries. Run on idle or explicit trigger, never during active query
    execution.
  - `sweep_query/4` — called by Runtime after a query re-executes to diff
    output entities and adjust refcounts.

  An input that goes away is removed with `Roux.Input.delete/3`; the
  entries that read it are then either executed again on demand or
  collected here as orphans.
  """

  alias Roux.{Database, Entity, Memo, Revision, Telemetry}

  @type sweep_result :: %{
          memo_entries_removed: non_neg_integer(),
          entities_removed: non_neg_integer(),
          duration_us: non_neg_integer()
        }

  # -- Public API -------------------------------------------------------------

  @doc """
  Performs a garbage collection sweep.

  Deletes all entities with refcount == 0, then cascades to delete orphaned
  memo entries (entries where any dependency's memo entry is missing).

  Returns statistics about what was cleaned. Emits `[:roux, :gc, :sweep]`
  telemetry.

  Must not run while any query is in a fixed-point iteration loop.
  """
  @spec sweep(Database.t()) :: sweep_result()
  def sweep(%Database{} = db) do
    start = System.monotonic_time(:microsecond)

    entities_removed = sweep_entities(db)
    memo_entries_removed = sweep_orphaned_memo_entries(db)

    # A manifest written before the sweep still holds what it removed: a
    # session that counted no write would not write another, and the
    # entries would come back with every restart.
    if memo_entries_removed > 0, do: Database.note_write(db)

    duration_us = System.monotonic_time(:microsecond) - start
    revision = Revision.current(db.revision)

    Telemetry.gc_sweep(
      Database.id(db),
      duration_us,
      memo_entries_removed,
      entities_removed,
      revision
    )

    %{
      memo_entries_removed: memo_entries_removed,
      entities_removed: entities_removed,
      duration_us: duration_us
    }
  end

  @doc """
  Diffs a query's output entities after re-execution.

  Decrements refcounts for entities in `old` but not `new`.
  Increments refcounts for entities in `new` but not `old`.

  Resilient to entities that have already been deleted by a prior sweep —
  `Entity.decrement_refcount/3` raises `ArgumentError` on missing entities,
  which is rescued here.

  ## Options

    * `:old` — entities from the previous execution (required)
    * `:new` — entities from the current execution (required)
  """
  @spec sweep_query(
          Database.t(),
          Memo.query_key(),
          keyword()
        ) :: :ok
  def sweep_query(%Database{} = db, _query_key, opts) do
    old_entities = Keyword.fetch!(opts, :old)
    new_entities = Keyword.fetch!(opts, :new)

    removed = old_entities -- new_entities
    added = new_entities -- old_entities

    Enum.each(removed, fn {module, entity_id} ->
      try do
        Entity.decrement_refcount(db, module, entity_id)
      rescue
        # Entity was deleted by a prior sweep.
        ArgumentError -> :ok
      end
    end)

    Enum.each(added, fn {module, entity_id} ->
      Entity.increment_refcount(db, module, entity_id)
    end)

    :ok
  end

  # -- Private helpers --------------------------------------------------------

  # Scans all entity tables for entities with refcount == 0 and deletes them.
  defp sweep_entities(%Database{} = db) do
    db.entity_registry
    |> :ets.tab2list()
    |> Enum.reduce(0, fn {module, tid}, acc ->
      # Entity ETS rows are {entity_id, fields_map, refcount}.
      # Match refcount == 0 at position 3.
      dead_ids = :ets.match(tid, {:"$1", :_, 0})

      Enum.each(dead_ids, fn [entity_id] ->
        Entity.delete(db, module, entity_id)
      end)

      acc + length(dead_ids)
    end)
  end

  # Cascades orphaned memo entry deletion to fixed-point.
  #
  # A memo entry is orphaned when it has non-empty dependencies and at least
  # one dependency's memo entry is missing. Deleting orphaned entries may
  # orphan further entries, so we loop until no more are found.
  defp sweep_orphaned_memo_entries(db) do
    sweep_orphaned_memo_entries(db, 0)
  end

  # Reads keys and dependencies only: no value is copied out of ETS, or
  # decoded, to find what points at nothing.
  defp sweep_orphaned_memo_entries(db, acc) do
    orphaned =
      Memo.reduce_dependencies(db, [], fn key, deps, orphaned ->
        if deps != [] and Enum.any?(deps, &orphaned_dep?(db, &1)),
          do: [key | orphaned],
          else: orphaned
      end)

    if orphaned == [] do
      acc
    else
      # Collected, not deleted: the entries that did not read an orphan keep
      # their certificates (`Roux.Memo.collect/2`).
      Enum.each(orphaned, &collect(db, &1))
      # Cascade: deleting these may orphan others.
      sweep_orphaned_memo_entries(db, acc + length(orphaned))
    end
  end

  # An input's entry has no dependencies, so only a hand-written one is
  # ever an orphan; it goes the conservative way.
  defp collect(db, {:input, _name, _key} = key), do: Memo.delete(db, key)
  defp collect(db, key), do: Memo.collect(db, key)

  # A dependency is orphaned when the thing it points at is gone.
  #
  # Entity-field dependencies are recorded in the same list as query and
  # input dependencies (see `Roux.Runtime.field/4`) but they are NOT memo
  # keys — `Memo.get/2` on one always misses. Treating that miss as an
  # orphan meant the first `sweep/1` would delete every memo entry
  # belonging to any query that reads an entity field, and then cascade to
  # everything downstream of those. For a consumer built on entities that
  # is the entire cache.
  #
  # It has never fired because nothing in `lib/` calls `sweep/1`, and the
  # existing orphan tests build their scenarios out of input and query keys
  # only, so the case was never exercised.
  #
  # An entity field is live as long as its entity row is. `sweep/1` reclaims
  # zero-refcount entities BEFORE this runs, so by the time a dependency is
  # examined the entity is either still there or has just been collected —
  # and a query that read a collected entity's fields genuinely is orphaned.
  #
  # Deliberately `get_fields/3` and not `alive?/3`. Refcount answers "does
  # any query still produce this entity", which is the question
  # `sweep_entities/1` asks; it is not the same as "does this row exist",
  # and `alive?/3` additionally RAISES on a reclaimed entity rather than
  # reporting it, which would make the rescue below invert the verdict.
  defp orphaned_dep?(db, {:entity_field, module, entity_id, _field}) do
    Entity.get_fields(db, module, entity_id) == :error
  rescue
    # The entity type was never registered. That is a programming error
    # rather than a reclaimed entity, so keep the entry: over-deletion
    # costs a recomputation of everything downstream, which is the failure
    # this clause exists to prevent in the first place.
    ArgumentError -> false
  end

  # An edge to an input's absence points at nothing by design.
  defp orphaned_dep?(_db, {:input_absent, _input_name, _key}), do: false

  # A code observation needs only the registry, not an executed query's memo.
  defp orphaned_dep?(_db, {:query_code, _name, _version}), do: false

  # A fan-out is orphaned when any of its members is.
  defp orphaned_dep?(db, {:parallel, _max, members}),
    do: Enum.any?(members, &orphaned_dep?(db, &1))

  defp orphaned_dep?(db, dep), do: Memo.changed_at(db, dep) == :miss
end
