defmodule Roux.Validation do
  @moduledoc """
  Determines whether a cached memo entry is still valid.

  The validation algorithm recursively checks dependencies to avoid
  recomputation when nothing has changed. Early cutoff is integrated:
  even after a dependency re-executes, if its value hasn't changed
  (`changed_at` stays old), downstream queries remain valid.

  ## The algorithm

  Four cases, checked in order:

  1. **No memo** — the query has never been computed. Return `:stale`.
  2. **Already validated** — `verified_at == current_rev`. Return `:valid`.
  - **Code version** — the entry was computed by another version of its
    query's code than the registered one (`Roux.Query`). Return
    `:stale`: it re-executes, and early cutoff keeps its `changed_at`
    when the value comes back the same.
  3. **Durability skip** — no input at this query's durability level (or
     below) has changed since `verified_at`. Update `verified_at` and
     return `:valid` without walking dependencies.
  4. **Walk dependencies** — for each dependency, call `ensure_fn` to
     bring it up to date, then check its `changed_at`. First stale dep
     short-circuits to `:stale`. All clean → update `verified_at`,
     return `:valid`.

  ## Dependency inversion

  Validation accepts an `ensure_fn` callback rather than depending on
  Runtime directly. Runtime provides its `ensure_up_to_date/2` as the
  callback, breaking the compile-time dependency cycle (see D13).
  """

  alias Roux.Database
  alias Roux.{Dependencies, Entity, Memo, Revision, Telemetry}

  @type ensure_fn :: (Database.t(), Memo.query_key() -> :ok)

  @doc """
  Validates whether a cached memo entry is still current.

  Returns `:valid` if the cached value can be reused, `:stale` if the
  query needs re-execution. Updates `verified_at` to the current revision
  as a side effect when the entry is valid.

  The `ensure_fn` callback is called for each dependency to bring it up
  to date before checking its `changed_at`. This is typically
  `Runtime.ensure_up_to_date/2`.
  """
  @spec validate(Database.t(), Memo.query_key(), ensure_fn()) :: :valid | :stale
  def validate(%Database{} = db, query_key, ensure_fn) when is_function(ensure_fn, 2) do
    {query_name, key} = decompose_query_key(query_key)
    current_rev = Revision.current(db.revision)

    Telemetry.validation_start(Database.id(db), query_name, key, current_rev)
    start_time = System.monotonic_time()

    generation = Memo.generation(db, query_key)
    token = {Dependencies.snapshot(db), generation}
    status = Dependencies.status(db, query_key)

    result =
      case status do
        :clean ->
          verify(db, query_key, current_rev, nil, token)
          :valid

        :stale ->
          :stale

        status ->
          do_validate(db, query_key, current_rev, query_name, key, ensure_fn, status, token)
      end

    if result == :valid, do: Dependencies.certify(db, query_key, generation, elem(token, 0))

    duration = System.monotonic_time() - start_time
    Telemetry.validation_stop(Database.id(db), query_name, key, current_rev, duration, result)

    result
  end

  @doc false
  @spec current?(Database.t(), Memo.query_key(), Revision.revision()) :: boolean()
  def current?(db, query_key, revision) do
    case Dependencies.status(db, query_key) do
      :clean -> true
      :disabled -> match?({:ok, ^revision, _}, Memo.verification_state(db, query_key))
      _ -> false
    end
  end

  # -- Private --

  # Reads only the fields each case needs. Every one of these used to come
  # from a full `Memo.get/2`, which deep-copies the entry's value out of ETS
  # — and none of the four cases looks at the value. See Memo.dep_state/2.
  defp do_validate(db, query_key, current_rev, query_name, key, ensure_fn, status, token) do
    case Memo.verification_state(db, query_key) do
      # Case 1: no memo.
      :miss ->
        :stale

      # Case 2: already validated this revision.
      {:ok, ^current_rev, _durability} when status == :disabled ->
        :valid

      {:ok, verified_at, durability} ->
        cond do
          # Computed by other code: no input moved, so no durability
          # check can see it. Before the skip, which would pass it.
          code_changed?(db, query_key, query_name) ->
            :stale

          # Case 3: durability skip.
          status == :disabled and
              Revision.last_changed_at_or_above(db.revision, durability) <= verified_at ->
            verify(db, query_key, current_rev, nil, token)
            Telemetry.durability_skip(Database.id(db), query_name, key, durability, current_rev)
            :valid

          # Case 4: walk dependencies. Only this path needs the dependency
          # list, so it is fetched here rather than alongside the above.
          true ->
            case Memo.dependencies(db, query_key) do
              {:ok, deps} ->
                state = {verified_at, durability}
                walk_dependencies(db, query_key, deps, state, current_rev, ensure_fn, token)

              :miss ->
                :stale
            end
        end
    end
  end

  defp code_changed?(_db, {:input, _input_name, _key}, _query_name), do: false

  defp code_changed?(db, query_key, query_name) do
    case Memo.code_version(db, query_key) do
      {:ok, version} -> version != Database.code_version(db, query_name)
      :miss -> true
    end
  end

  # An input depends on nothing, and its durability is its own — the
  # level it was set at (`Roux.Input.set/5`) — not a minimum over
  # dependencies: an empty walk's `:high` would raise it, and every later
  # write at its level would then advance the revision at `:high`, where
  # nothing skips its walk.
  defp walk_dependencies(
         db,
         {:input, _name, _key} = query_key,
         [],
         _state,
         current_rev,
         _fn,
         token
       ) do
    verify(db, query_key, current_rev, nil, token)
    :valid
  end

  defp walk_dependencies(db, query_key, deps, {verified_at, was}, current_rev, ensure_fn, token) do
    case check_deps(db, deps, verified_at, ensure_fn, :high) do
      {:clean, durability} ->
        # Refresh durability, not just verified_at. It is the minimum over
        # transitive inputs and is otherwise only recomputed when an entry
        # EXECUTES — but early cutoff means a dependent is usually
        # validated without executing, so a stale level would persist and
        # then skip a change at a lower one. The walk just read every
        # dependency's entry, so the current minimum is already in hand.
        verify(db, query_key, current_rev, durability, token)

        # A manifest keeps no derived entry of `:low` durability
        # (`Roux.Lang.Manifest`), so a level that moves to or from `:low`
        # moves what the next manifest holds, with nothing executed: it
        # counts as a write, or a session would keep a manifest without
        # the entry.
        if :low in [was, durability] and was != durability, do: Database.note_write(db)
        :valid

      :stale ->
        :stale
    end
  end

  # Never advance verified_at using a walk that overlapped an input write.
  # In particular, a writer may have advanced the revision but not stored its
  # value yet. Its later changed_at must still be newer than this memo's proof.
  defp verify(db, key, revision, durability, {token, generation}) do
    if db.dependencies == nil or (token != nil and Dependencies.snapshot(db) == token) or
         Dependencies.status(db, key) == :disabled do
      Memo.verify_generation(db, key, generation, revision, durability)
    end

    :ok
  end

  defp check_deps(_db, [], _verified_at, _ensure_fn, durability), do: {:clean, durability}

  defp check_deps(db, [{:query_code, name, version} | rest], verified_at, ensure_fn, durability) do
    if Database.code_version(db, name) == version,
      do: check_deps(db, rest, verified_at, ensure_fn, durability),
      else: :stale
  end

  # Entity field dependencies are checked by reading the field's changed_at
  # directly from the entity table. No ensure_fn call needed — entities are
  # updated in place by the query that creates them.
  defp check_deps(
         db,
         [{:entity_field, module, entity_id, field_name} | rest],
         verified_at,
         ensure_fn,
         durability
       ) do
    changed_at = Entity.field_changed_at(db, module, entity_id, field_name)

    if changed_at > verified_at do
      :stale
    else
      # Entities carry no durability of their own, so they neither raise
      # nor lower the minimum.
      check_deps(db, rest, verified_at, ensure_fn, durability)
    end
  rescue
    ArgumentError -> :stale
  end

  # An input read while it had no value (`Roux.Runtime.input/4` with a
  # default) is clean for as long as it has none. A value there now is the
  # change: the entry executed or was validated while the input was
  # absent, so the value arrived after. It carries the durability the
  # input was registered with, as a read of a value would.
  defp check_deps(
         db,
         [{:input_absent, input_name, key} | rest],
         verified_at,
         ensure_fn,
         durability
       ) do
    with :miss <- Memo.changed_at(db, {:input, input_name, key}),
         {:ok, input_durability} <- registered_durability(db, input_name) do
      check_deps(db, rest, verified_at, ensure_fn, min_durability(durability, input_durability))
    else
      _set_or_unregistered -> :stale
    end
  end

  # A fan-out (`Roux.Runtime.parallel/3`): `ensure_fn` brings every
  # member up to date at once, then each is checked for a change.
  defp check_deps(
         db,
         [{:parallel, _max, members} = group | rest],
         verified_at,
         ensure_fn,
         durability
       ) do
    ensure_fn.(db, group)

    case members_state(db, members, verified_at, durability) do
      {:clean, durability} -> check_deps(db, rest, verified_at, ensure_fn, durability)
      :stale -> :stale
    end
  end

  defp check_deps(db, [dep | rest], verified_at, ensure_fn, durability) do
    ensure_fn.(db, dep)

    # `dep_state/2` rather than `get/2`: this asks only for `changed_at` and
    # `durability`, and reading them through a full entry deep-copies the
    # dependency's value out of ETS for nothing. See Memo.dep_state/2 — it
    # was 747x the cost on realistic values and dominated the per-edit
    # budget, because validation touches every dependency of every node.
    case Memo.dep_state(db, dep) do
      {:ok, changed_at, _durability} when changed_at > verified_at ->
        :stale

      {:ok, _changed_at, dep_durability} ->
        check_deps(db, rest, verified_at, ensure_fn, min_durability(durability, dep_durability))

      # Dependency removed after ensure_fn — treat as stale.
      :miss ->
        :stale
    end
  end

  defp members_state(_db, [], _verified_at, durability), do: {:clean, durability}

  defp members_state(db, [member | rest], verified_at, durability) do
    case Memo.dep_state(db, member) do
      {:ok, changed_at, _durability} when changed_at > verified_at ->
        :stale

      {:ok, _changed_at, member_durability} ->
        members_state(db, rest, verified_at, min_durability(durability, member_durability))

      :miss ->
        :stale
    end
  end

  defp registered_durability(db, input_name) do
    {:ok, Database.input_durability(db, input_name)}
  rescue
    ArgumentError -> :error
  end

  # `:low` is absorbing, matching Runtime's propagation.
  defp min_durability(:low, _), do: :low
  defp min_durability(_, :low), do: :low
  defp min_durability(:medium, _), do: :medium
  defp min_durability(_, :medium), do: :medium
  defp min_durability(_, _), do: :high

  # Extracts query_name and key for telemetry from the query_key tuple.
  defp decompose_query_key({:input, input_name, key}), do: {:input, {input_name, key}}
  defp decompose_query_key({query_name, key}), do: {query_name, key}
end
