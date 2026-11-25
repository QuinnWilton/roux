defmodule Roux.Memo do
  @moduledoc """
  Memo table: the cache layer that stores query results.

  Each entry records the computed value, when it changed, when it was last
  validated, and what dependencies were read during computation. This is the
  data structure that makes incrementality work.

  Entries are stored as flat tuples in ETS for efficiency and to support
  atomic partial updates via `:ets.select_replace/2`.

  ## Restored values stay encoded

  An entry restored from a manifest (`restore_persisted/2`) keeps its
  value in the external term format until something reads it: `get/2`,
  `entries/1` and `reduce_entries/3` decode it on the way out, and the
  value-free accessors never touch it. A warm run validates thousands of
  entries and reads the values of a handful, so decoding every value up
  front and copying it into ETS was most of the cost of restoring a
  manifest (on a 350-module scry project, 13 million words decoded and
  copied, of which a warm run that changed nothing reads about 15,000).
  The encoding also goes back out unchanged: `persisted/2` hands a
  still-encoded value to the next manifest without encoding it again.

  Live values keep their first persistence encoding beside the decoded value.
  Later checkpoints reuse those bytes; reads still return the decoded value.
  Replacement clears the encoding, while equal-value recomputation preserves it.

  Nothing writes a decoded value back into the table. Doing that safely
  would need a compare-and-swap against a concurrent `put/3` of a newer
  entry for the same key, and a lost race would pair the newer entry's
  metadata with the older value. A process that reads a restored value
  more than once caches it itself (`Roux.Runtime` does, per revision).

  ## Values held by digest

  An entry of a `store: :blob` query (`Roux.Query`) restored from a
  manifest holds a loose `{:blob, digest}` or packed-record locator: its
  value is in the database's `Roux.Blob` store (`Roux.Database.new/1`'s `blob:`),
  read from there by the first read that needs it. A value whose blob is
  gone — collected, or no store to read it from — reads as absent:
  `get/2` misses it, and `fetch_value/2` says so, for a caller that
  recomputes it (`Roux.Runtime` does, transparently).
  """

  alias Roux.{Blob, Database, Dependencies}
  alias Roux.Memo.Entry
  alias Roux.Memo.Value
  alias Roux.Revision

  @type query_key :: {query_name :: atom(), key :: term()} | {:input, atom(), term()}

  @typedoc """
  What an entry read: a query or input, an entity field, the absence
  of an input (`{:input_absent, input_name, key}`, recorded by
  `Roux.Runtime.input/4` with a default), a query code version
  (`Roux.Runtime.query_code/2`), or a fan-out's queries
  (`{:parallel, max_concurrency, keys}`, recorded by
  `Roux.Runtime.parallel/3`).
  """
  @type dependency ::
          query_key()
          | {:entity_field, module(), term(), atom()}
          | {:input_absent, atom(), term()}
          | {:query_code, atom(), binary() | nil}
          | {:parallel, pos_integer(), [query_key()]}

  @typedoc """
  A value as a manifest holds it: inline ETF, a loose blob digest, or a
  packed record's logical digest and physical location.
  """
  @type encoded ::
          binary()
          | {:blob, Blob.digest()}
          | {:packed, Blob.digest(), Blob.digest(), non_neg_integer(), pos_integer()}

  @typedoc false
  @type encoding_cache :: {:inline, binary()} | {:term, Blob.digest(), binary()}

  @typep publisher ::
           (encoding_cache() | nil, encoded() | nil ->
              encoded() | {:pending, Blob.digest()} | :missing)

  @typedoc """
  An entry as a manifest persists it: every field of `Roux.Memo.Entry`
  but `persist` (implied by the encoding), with the value encoded. See
  `persisted/3`.
  """
  @type persisted ::
          persisted_row(encoded())

  @typep persisted_row(value) ::
           {query_key(), hash :: integer(), changed_at :: Revision.revision(),
            verified_at :: Revision.revision(), [dependency()], Revision.durability(),
            output_entities :: [{module(), term()}], value, code_version :: binary() | nil,
            blobs :: [Blob.digest()]}

  # -- ETS tuple layout --
  #
  # {query_key, value, hash, changed_at, verified_at, dependencies, durability, output_entities, encoded,
  #  pos 1      pos 2  pos 3 pos 4       pos 5        pos 6         pos 7       pos 8            pos 9
  #  code_version, persist, blobs, generation}
  #  pos 10        pos 11   pos 12 pos 13
  #
  # `encoded` is nil when `value` holds the entry's value, and — when the
  # entry was restored and has not been replaced since — the value in the
  # external term format, a loose blob or packed locator; `value` is then nil and
  # means nothing. A live value can also hold {:live, encoding, receipt}:
  # cached bytes and an optional locator in db.blob. Cache writes compare the
  # exact incarnation (or input value); replacement resets it atomically with
  # the value. Equal-value updates leave both alone. `blobs` are the digests
  # the entry's value names (`Roux.Runtime.hold/1`), kept alive by the manifest.

  # Level 1 is a fifth of the default level's encode time for a fifth
  # more bytes. Against no compression, it takes twice as long to encode
  # and decodes as fast, and it keeps the manifest, and the memory an
  # undecoded value holds, a third of the size.
  @value_opts [{:compressed, 1}]

  @doc """
  Looks up a memo entry. Returns `{:ok, entry}`, or `:miss` — also for
  an entry whose value's blob is gone (see "Values held by digest").
  """
  @spec get(Database.t(), query_key()) :: {:ok, Entry.t()} | :miss
  def get(%Database{memo_table: table} = db, key) do
    case :ets.lookup(table, key) do
      [tuple] ->
        case to_entry(db, tuple) do
          {:ok, entry} -> {:ok, entry}
          :missing -> :miss
        end

      [] ->
        :miss
    end
  end

  @doc """
  An entry's value: `{:ok, value}`, `:miss` when there is no entry, or
  `:missing` for an entry whose value's blob is gone.
  """
  @spec fetch_value(Database.t(), query_key()) :: {:ok, term()} | :miss | :missing
  def fetch_value(%Database{memo_table: table} = db, key) do
    case :ets.lookup(table, key) do
      [tuple] -> value_of(db, tuple)
      [] -> :miss
    end
  end

  @doc false
  @spec fetch_versioned_value(Database.t(), query_key()) ::
          {:ok, Revision.revision(), reference() | nil, term()} | :miss | :missing
  def fetch_versioned_value(%Database{memo_table: table} = db, key) do
    case :ets.lookup(table, key) do
      [tuple] ->
        with {:ok, value} <- value_of(db, tuple) do
          {:ok, elem(tuple, 3), elem(tuple, 12), value}
        end

      [] ->
        :miss
    end
  end

  @doc """
  The logical digest of a restored `store: :blob` value: `{:ok, digest}`,
  or `:none` for a live or inline value. Reads no value bytes.

  A packed value's digest identifies the value, not its physical file.
  Internal storage code uses `held_locator/2` and Roux.Memo.Value.roots/1
  to find the backing blob.
  """
  @spec held_digest(Database.t(), query_key()) :: {:ok, Blob.digest()} | :none
  def held_digest(%Database{memo_table: table}, key) do
    case :ets.lookup_element(table, key, 9, :missing) do
      {:blob, digest} -> {:ok, digest}
      {:packed, digest, _pack, _offset, _length} -> {:ok, digest}
      _other -> :none
    end
  end

  @doc false
  @spec held_locator(Database.t(), query_key()) :: {:ok, encoded()} | :none
  def held_locator(%Database{memo_table: table}, key) do
    case :ets.lookup_element(table, key, 9, :missing) do
      {:blob, _digest} = handle -> {:ok, handle}
      {:packed, _digest, _pack, _offset, _length} = handle -> {:ok, handle}
      _other -> :none
    end
  end

  @doc false
  @spec remember_encoding(
          Database.t(),
          query_key(),
          reference() | nil,
          term(),
          {Blob.digest(), binary()}
        ) :: :ok
  def remember_encoding(%Database{memo_table: table}, key, generation, value, {digest, bytes}) do
    case :ets.lookup(table, key) do
      [row] when elem(row, 12) == generation ->
        if live_encoding?(elem(row, 8)) do
          cache = {:term, digest, bytes}
          receipt = matching_receipt(elem(row, 8), digest)
          replace_encoding(table, key, generation, value, elem(row, 8), {:live, cache, receipt})
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  Reads just the two fields dependency validation needs, without
  materializing the entry's value.

  Validation asks one question of each dependency — "did you change after I
  was verified, and how durable are you?" — and answering it through
  `get/2` copies the dependency's whole value out of ETS to read two
  integers.

  That is not the cheap operation it looks like. ETS copies terms on read;
  a large binary is refcounted and so escapes with a pointer copy, but a
  memoized *structure* does not. Fact rows — lists of lists of short
  binaries, which is what most of planchette's memo values are — get deep
  copied in full. Measured at **747×** the cost of reading the two fields
  directly, and validating a dependency graph touches every dependency of
  every node, so it dominated the per-edit budget: a comment edit on a
  256-module project spent 2.5s validating entries it then discarded.

  Returns `{:ok, changed_at, durability}` or `:miss`.
  """
  @spec dep_state(Database.t(), query_key()) ::
          {:ok, Roux.Revision.revision(), Roux.Revision.durability()} | :miss
  def dep_state(%Database{memo_table: table}, key) do
    # changed_at is position 4, durability position 7 (see the layout above).
    # `lookup_element/4` returns the default rather than raising on a
    # missing key, so a concurrent delete between the two reads surfaces as
    # a miss instead of an exception.
    case :ets.lookup_element(table, key, 4, :missing) do
      :missing ->
        :miss

      changed_at ->
        case :ets.lookup_element(table, key, 7, :missing) do
          :missing -> :miss
          durability -> {:ok, changed_at, durability}
        end
    end
  end

  @doc """
  Reads an entry's `verified_at` and `durability` without its value.

  The first two questions validation asks of an entry — "have I already
  checked you this revision?" and "can I skip you on durability?" — and
  neither needs the value. See `dep_state/2` for why reading it anyway is
  expensive.

  Returns `{:ok, verified_at, durability}` or `:miss`.
  """
  @spec verification_state(Database.t(), query_key()) ::
          {:ok, Roux.Revision.revision(), Roux.Revision.durability()} | :miss
  def verification_state(%Database{memo_table: table}, key) do
    # verified_at is position 5, durability position 7.
    case :ets.lookup_element(table, key, 5, :missing) do
      :missing ->
        :miss

      verified_at ->
        case :ets.lookup_element(table, key, 7, :missing) do
          :missing -> :miss
          durability -> {:ok, verified_at, durability}
        end
    end
  end

  @doc """
  Reads what re-executing an entry needs from the entry it replaces — its
  hash, `changed_at` and output entities — without its value.

  The three fields are read one at a time, so a `put/3` racing the read
  can mix two entries' fields: read it where no other put of the key can
  happen (`Roux.Runtime` reads it while it holds the key's computation
  claim).

  Returns `{:ok, hash, changed_at, output_entities}` or `:miss`.
  """
  @spec prior_state(Database.t(), query_key()) ::
          {:ok, integer(), Revision.revision(), [{module(), term()}]} | :miss
  def prior_state(%Database{memo_table: table}, key) do
    # hash is position 3, changed_at position 4, output_entities position 8.
    with hash when hash != :missing <- :ets.lookup_element(table, key, 3, :missing),
         changed_at when changed_at != :missing <- :ets.lookup_element(table, key, 4, :missing),
         outputs when outputs != :missing <- :ets.lookup_element(table, key, 8, :missing) do
      {:ok, hash, changed_at, outputs}
    else
      :missing -> :miss
    end
  end

  @doc false
  # The caller has already proved equal values. Storage locators and live
  # encoding caches do not change the persisted result's dependency metadata.
  @spec same_persistence?(Database.t(), query_key(), reference() | nil, Entry.t()) :: boolean()
  def same_persistence?(%Database{memo_table: table}, key, generation, %Entry{} = entry) do
    expected =
      {entry.hash, entry.changed_at, entry.verified_at, entry.dependencies, entry.durability,
       entry.output_entities, entry.code_version, entry.persist, entry.blobs}

    guards = [
      {:"=:=", {:element, 1, :"$_"}, {:const, key}},
      {:"=:=", {:element, 13, :"$_"}, {:const, generation}}
    ]

    # Inputs and databases without reverse tracking lack incarnation tokens.
    # Compare the decoded value too; restored values conservatively differ.
    guards =
      if is_nil(generation) do
        guards ++
          [
            {:"=:=", {:element, 2, :"$_"}, {:const, entry.value}},
            {:orelse, {:"=:=", {:element, 9, :"$_"}, nil},
             {:"=:=", {:element, 1, {:element, 9, :"$_"}}, :live}}
          ]
      else
        guards
      end

    state =
      :ets.select(table, [
        {{literal_pattern(key), :_, :"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :_, :"$7", :"$8",
          :"$9", :_}, guards, [{{:"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :"$8", :"$9"}}]}
      ])

    state === [expected]
  end

  @doc "Reads an entry's `changed_at` without its value."
  @spec changed_at(Database.t(), query_key()) :: {:ok, Roux.Revision.revision()} | :miss
  def changed_at(%Database{memo_table: table}, key) do
    case :ets.lookup_element(table, key, 4, :missing) do
      :missing -> :miss
      changed_at -> {:ok, changed_at}
    end
  end

  @doc "Reads an entry's `code_version` without its value."
  @spec code_version(Database.t(), query_key()) :: {:ok, binary() | nil} | :miss
  def code_version(%Database{memo_table: table}, key) do
    case :ets.lookup_element(table, key, 10, :missing) do
      :missing -> :miss
      version -> {:ok, version}
    end
  end

  @doc "Reads dependencies, code version, persistence and generation atomically, without the value."
  @spec trace_state(Database.t(), query_key()) ::
          {:ok, [dependency()], binary() | nil, Entry.persist(), reference() | nil} | :miss
  def trace_state(%Database{memo_table: table}, key) do
    case :ets.select(table, [
           {{literal_pattern(key), :_, :_, :_, :_, :"$1", :_, :_, :_, :"$2", :"$3", :_, :"$4"},
            [{:"=:=", {:element, 1, :"$_"}, {:const, key}}],
            [{{:ok, :"$1", :"$2", :"$3", :"$4"}}]}
         ]) do
      [state] -> state
      [] -> :miss
    end
  end

  @doc """
  Every entry's key and dependencies, folded without touching a value:
  the dependency graph, for a pass over it (a manifest's transient
  cascade, a GC sweep).
  """
  @spec reduce_dependencies(Database.t(), acc, (query_key(), [dependency()], acc -> acc)) :: acc
        when acc: term()
  def reduce_dependencies(%Database{memo_table: table}, acc, fun) when is_function(fun, 3) do
    table
    |> :ets.select([
      {{:"$1", :_, :_, :_, :_, :"$2", :_, :_, :_, :_, :_, :_, :_}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.reduce(acc, fn {key, deps}, acc -> fun.(key, deps, acc) end)
  end

  @doc "The keys of the entries whose `persist` is `persist`."
  @spec keys_persisted_as(Database.t(), Entry.persist()) :: [query_key()]
  def keys_persisted_as(%Database{memo_table: table}, persist) do
    :ets.select(table, [
      {{:"$1", :_, :_, :_, :_, :_, :_, :_, :_, :_, persist, :_, :_}, [], [:"$1"]}
    ])
  end

  @doc """
  The entries of registered queries computed by another code version
  than their query's, or that observed another version of a query's
  code (`{:query_code, name, version}`): restored entries no run has
  demanded since their code changed. Their values can never be served
  again as they are.
  """
  @spec outdated_keys(Database.t()) :: [query_key()]
  def outdated_keys(%Database{memo_table: table} = db) do
    table
    |> :ets.select([
      {{:"$1", :_, :_, :_, :_, :"$2", :_, :_, :_, :"$3", :_, :_, :_}, [],
       [{{:"$1", :"$2", :"$3"}}]}
    ])
    |> Enum.flat_map(fn
      {{name, _} = key, deps, code} when is_atom(name) and name != :input ->
        if outdated_code?(db, name, code) or Enum.any?(deps, &observed_outdated?(db, &1)),
          do: [key],
          else: []

      {_key, _deps, _code} ->
        []
    end)
  end

  defp outdated_code?(db, name, code),
    do: Database.query_registered?(db, name) and Database.code_version(db, name) != code

  defp observed_outdated?(db, {:query_code, name, version}),
    do: Database.code_version(db, name) != version

  defp observed_outdated?(db, {:parallel, _max, members}),
    do: Enum.any?(members, &observed_outdated?(db, &1))

  defp observed_outdated?(_db, _dependency), do: false

  @doc false
  @spec unproven_keys(Database.t()) :: [query_key()]
  def unproven_keys(%Database{dependencies: nil}), do: []

  def unproven_keys(%Database{memo_table: table} = db) do
    table
    |> :ets.select([
      {{:"$1", :_, :_, :_, :_, :_, :_, :_, :_, :_, :_, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.flat_map(fn {key, generation} ->
      if Dependencies.persistable?(db, key, generation), do: [], else: [key]
    end)
  end

  @doc "Reads an entry's `durability` without its value."
  @spec durability(Database.t(), query_key()) :: {:ok, Roux.Revision.durability()} | :miss
  def durability(%Database{memo_table: table}, key) do
    case :ets.lookup_element(table, key, 7, :missing) do
      :missing -> :miss
      durability -> {:ok, durability}
    end
  end

  @doc """
  Reads an entry's dependency list without its value.

  Only needed on the path that actually walks dependencies, which is why it
  is separate from `verification_state/2` rather than returned alongside.
  """
  @spec dependencies(Database.t(), query_key()) :: {:ok, [dependency()]} | :miss
  def dependencies(%Database{memo_table: table}, key) do
    # dependencies is position 6.
    case :ets.lookup_element(table, key, 6, :missing) do
      :missing -> :miss
      deps -> {:ok, deps}
    end
  end

  @doc """
  Stores a memo entry, overwriting any existing entry for this key.

  Called after successful query execution with the buffered result.
  """
  @spec put(Database.t(), query_key(), Entry.t()) :: :ok
  def put(%Database{} = db, key, %Entry{} = entry) do
    Dependencies.mutate(db, :all, fn -> publish(db, key, entry, false, :restored) end)
    :ok
  end

  @doc false
  @spec generation(Database.t(), query_key()) :: reference() | nil
  def generation(%Database{dependencies: nil}, _key), do: nil

  def generation(%Database{memo_table: table}, key),
    do: :ets.lookup_element(table, key, 13, nil)

  @doc false
  @spec put_input(Database.t(), query_key(), Entry.t()) :: :ok
  def put_input(%Database{memo_table: table} = db, key, entry) do
    Dependencies.forget(db, key)
    :ets.insert(table, to_tuple(key, entry, nil))
    :ok
  end

  @doc false
  # Removes an input's entry and answers the durability it was set at:
  # one operation, so a concurrent `put_input/3` is either removed whole
  # or kept whole.
  @spec take_input(Database.t(), query_key()) :: {:ok, Revision.durability() | nil} | :miss
  def take_input(%Database{memo_table: table} = db, {:input, _name, _key} = key) do
    Dependencies.forget(db, key)

    case :ets.take(table, key) do
      [row] -> {:ok, elem(row, 6)}
      [] -> :miss
    end
  end

  @doc false
  @spec publish(Database.t(), query_key(), Entry.t(), boolean(), Dependencies.token() | :restored) ::
          reference() | nil
  def publish(db, key, entry, unchanged?, token) do
    generation = if db.dependencies, do: make_ref()

    Dependencies.publish(db, key, generation, entry.dependencies, token, fn ->
      if unchanged? do
        put_equal(db, key, entry, generation)
      else
        :ets.insert(db.memo_table, to_tuple(key, entry, generation))
      end

      generation
    end)
  end

  @doc """
  Stores `entry` over an entry whose value is equal to (`===`)
  `entry.value`, keeping the stored value.

  Re-execution that comes back to the value it had (early cutoff)
  rewrites everything about the entry but its value. Keeping the stored
  value saves copying the equal new one into the table and, for a value
  restored from a manifest and not yet replaced, keeps its encoding, so
  the next manifest does not encode it again. The caller vouches for the
  equality; nothing here compares the values.

  Behaves as `put/3` when there is no stored entry.
  """
  @spec put_unchanged(Database.t(), query_key(), Entry.t()) :: :ok
  def put_unchanged(db, key, entry) do
    Dependencies.mutate(db, :all, fn -> publish(db, key, entry, true, :restored) end)
    :ok
  end

  defp put_equal(%Database{memo_table: table}, key, %Entry{} = e, generation) do
    # Positions 3 to 8 and 10; the value (2) and its encoding (9) stay.
    fields = [
      {3, e.hash},
      {4, e.changed_at},
      {5, e.verified_at},
      {6, e.dependencies},
      {7, e.durability},
      {8, e.output_entities},
      {10, e.code_version},
      {11, e.persist},
      {12, e.blobs},
      {13, generation}
    ]

    if :ets.update_element(table, key, fields),
      do: :ok,
      else: :ets.insert(table, to_tuple(key, e, generation))
  end

  @doc """
  Updates only the `verified_at` field of an existing entry.

  Called when validation determines the cached value is still valid (early
  cutoff). Uses `:ets.select_replace/2` for atomicity — the entry is never
  partially updated.

  A no-op if no entry exists for the given key.
  """
  @spec update_verified(Database.t(), query_key(), Roux.Revision.revision()) :: :ok
  def update_verified(%Database{memo_table: table}, key, revision) do
    # Atomically update only verified_at (position 5 in the ETS tuple).
    # No-op if no entry exists for this key.
    :ets.update_element(table, key, {5, revision})
    :ok
  end

  @doc """
  Updates `verified_at` and `durability` together.

  Durability is the minimum over an entry's transitive inputs, computed
  when the entry EXECUTES. Early cutoff means a dependent is frequently
  validated WITHOUT executing, so without refreshing it here an entry
  keeps whatever level it was first computed with — and then skips a
  change at a lower level, serving a stale value with no error. Validation
  already reads every dependency's entry, so the current minimum is in
  hand exactly where it needs to be written.
  """
  @spec update_verified(Database.t(), query_key(), non_neg_integer(), Revision.durability()) ::
          :ok
  def update_verified(%Database{memo_table: table}, key, revision, durability) do
    # verified_at is position 5, durability position 7.
    :ets.update_element(table, key, [{5, revision}, {7, durability}])
    :ok
  end

  @doc false
  @spec verify_generation(
          Database.t(),
          query_key(),
          reference() | nil,
          Revision.revision(),
          Revision.durability() | nil
        ) :: :ok
  def verify_generation(%Database{dependencies: nil} = db, key, _generation, revision, durability) do
    if durability,
      do: update_verified(db, key, revision, durability),
      else: update_verified(db, key, revision)
  end

  def verify_generation(%Database{memo_table: table}, key, generation, revision, durability) do
    # Match the incarnation and update in the same ETS operation. A validator
    # that raced a replacement must not advance the new entry's proof.
    {key_pattern, key_result} = replacement_key(key)

    :ets.select_replace(table, [
      {{key_pattern, :"$1", :"$2", :"$3", :_, :"$4", :"$5", :"$6", :"$7", :"$8", :"$9", :"$10",
        generation}, [{:"=:=", {:element, 1, :"$_"}, {:const, key}}],
       [
         {{key_result, :"$1", :"$2", :"$3", revision, :"$4", durability || :"$5", :"$6", :"$7",
           :"$8", :"$9", :"$10", {:const, generation}}}
       ]}
    ])

    :ok
  end

  # A replacement must retain the matched key, even when the match head cannot
  # express it literally. Ordinary keys still use ETS's indexed lookup.
  defp replacement_key(key) do
    if literal_key?(key), do: {key, {:const, key}}, else: {:"$14", :"$14"}
  end

  defp literal_key?(term) when is_map(term), do: false

  defp literal_key?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.all?(&literal_key?/1)

  defp literal_key?([head | tail]), do: literal_key?(head) and literal_key?(tail)

  defp literal_key?(term) when is_atom(term),
    do: term != :_ and not String.starts_with?(Atom.to_string(term), "$")

  defp literal_key?(_term), do: true

  # Most keys bind the table key directly. Maps and match-specification atoms
  # need a broader pattern, narrowed by the exact-key guard above.
  defp literal_pattern(term) when is_map(term), do: :_

  defp literal_pattern(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.map(&literal_pattern/1) |> List.to_tuple()

  defp literal_pattern([head | tail]), do: [literal_pattern(head) | literal_pattern(tail)]

  defp literal_pattern(term) when is_atom(term) do
    if term == :_ or String.starts_with?(Atom.to_string(term), "$"), do: :_, else: term
  end

  defp literal_pattern(term), do: term

  @doc """
  Removes a memo entry. No-op if the key doesn't exist.

  A manual memo write: it discards every validation certificate of the
  database (`Roux.Dependencies`), so everything demanded next executes,
  with no early cutoff. To remove an input, use `Roux.Input.delete/3`,
  which marks only the input's readers; `Roux.GC.sweep/1` collects
  orphaned entries the same way.
  """
  @spec delete(Database.t(), query_key()) :: :ok
  def delete(%Database{memo_table: table} = db, key) do
    Dependencies.mutate(db, :all, fn ->
      Dependencies.forget(db, key)
      :ets.delete(table, key)
      :ok
    end)
  end

  @doc false
  # Removes a derived entry the collector found orphaned (`Roux.GC`).
  #
  # Unlike `delete/2` this keeps every other entry's certificate: only
  # the entry's readers are marked, as an input write marks its readers.
  # That is sound for a derived entry and not for an arbitrary one. A
  # query is pure, so computing it again changes no value: a reader that
  # outlives it finds it computed anew and is validated against it in the
  # ordinary way, and an entry that never read it has nothing to learn.
  # Removing an input's entry this way would change a value with no
  # revision to say so (`Roux.Input.delete/3` is how an input goes away).
  @spec collect(Database.t(), query_key()) :: :ok
  def collect(%Database{memo_table: table} = db, {_name, _key} = key) do
    Dependencies.mutate(db, key, fn ->
      Dependencies.forget(db, key)
      :ets.delete(table, key)
      :ok
    end)
  end

  @doc """
  Clears all memo entries. Called on database reset.
  """
  @spec delete_all(Database.t()) :: :ok
  def delete_all(%Database{memo_table: table} = db) do
    Dependencies.mutate(db, :all, fn ->
      :ets.delete_all_objects(table)
      Dependencies.clear(db)
    end)
  end

  @doc """
  Returns all memo entries with their keys.

  Returns `[{query_key, entry}]` rather than `[entry]` so that callers (e.g.
  GC) can identify entries for deletion without a second lookup. Every
  value is materialized, restored ones decoded.
  """
  @spec entries(Database.t()) :: [{query_key(), Entry.t()}]
  def entries(%Database{memo_table: table} = db) do
    table
    |> :ets.tab2list()
    |> Enum.flat_map(&entry_pairs(db, &1))
  end

  @doc """
  Folds over every entry as `{query_key, entry}` without materializing
  the table as a list: each entry is copied out of ETS on its own turn
  (a restored value decoded) and is garbage once the reducer is done
  with it. An entry whose value's blob is gone is passed over.
  """
  @spec reduce_entries(Database.t(), acc, ({query_key(), Entry.t()}, acc -> acc)) :: acc
        when acc: term()
  def reduce_entries(%Database{memo_table: table} = db, acc, fun) when is_function(fun, 2) do
    :ets.foldl(
      fn tuple, acc ->
        case entry_pairs(db, tuple) do
          [pair] -> fun.(pair, acc)
          [] -> acc
        end
      end,
      acc,
      table
    )
  end

  @doc """
  The entries `keep?` accepts, in the form a manifest persists them.

  `keep?` receives each entry's key and durability — and, when it takes
  three arguments, its `persist` (`Roux.Memo.Entry`) — before its value
  is touched. A restored value that was never replaced goes out in the
  encoding it came in with, or by the digest it was held by; any other
  live value reuses its cached encoding. The legacy `hold` callback receives
  a `:blob` value and returns its persisted handle. The internal
  `{:encoded, publisher}` form receives cached bytes and any existing handle,
  separating encoding from the writer's storage and packing decisions.
  """
  @spec persisted(
          Database.t(),
          (query_key(), Revision.durability() -> boolean())
          | (query_key(), Revision.durability(), Entry.persist() -> boolean()),
          (term() -> encoded()) | {:encoded, publisher()} | nil
        ) :: [persisted_row(encoded() | {:pending, Blob.digest()} | :missing)]
  def persisted(db, keep?, hold \\ nil)

  def persisted(%Database{} = db, keep?, hold) when is_function(keep?, 2),
    do: persisted(db, fn key, durability, _persist -> keep?.(key, durability) end, hold)

  def persisted(%Database{memo_table: table} = db, keep?, hold) when is_function(keep?, 3) do
    :ets.foldl(
      fn {key, _value, hash, changed_at, verified_at, deps, durability, outputs, _encoded, code,
          persist, blobs, generation} = row,
         acc ->
        if keep?.(key, durability, persist) and Dependencies.persistable?(db, key, generation) do
          encoded = persist_value(db, row, hold)

          [
            {key, hash, changed_at, verified_at, deps, durability, outputs, encoded, code, blobs}
            | acc
          ]
        else
          acc
        end
      end,
      [],
      table
    )
  end

  # Structured publishers separate encoding from placement, so live bytes can
  # be reused whether the writer chooses a loose blob, a pack, or inline data.
  defp persist_value(db, row, {:encoded, publisher}) do
    case elem(row, 8) do
      {:live, _encoding, receipt} -> publisher.(live_cache(db, row), receipt)
      nil -> publisher.(live_cache(db, row), nil)
      restored -> publisher.(nil, restored)
    end
  end

  defp persist_value(db, row, hold) do
    case elem(row, 8) do
      nil -> persist_live(db, row, hold)
      {:live, _, _} -> persist_live(db, row, hold)
      restored -> restored
    end
  end

  defp persist_live(db, row, hold) do
    if elem(row, 10) == :blob and is_function(hold, 1) do
      hold.(elem(row, 1))
    else
      db |> live_cache(row, :inline) |> cache_bytes()
    end
  end

  defp live_cache(db, row), do: live_cache(db, row, elem(row, 10))

  defp live_cache(%Database{memo_table: table}, row, kind) do
    case {elem(row, 8), kind} do
      {{:live, {:term, _, _} = cache, _receipt}, :blob} ->
        cache

      {{:live, {:term, _, bytes}, _receipt}, _} ->
        {:inline, bytes}

      {{:live, {:inline, _} = cache, _receipt}, kind} when kind != :blob ->
        cache

      _ ->
        value = elem(row, 1)

        cache =
          if kind == :blob do
            {digest, bytes} = Blob.encode_term(value)
            {:term, digest, bytes}
          else
            {:inline, encode_value(value)}
          end

        replace_encoding(
          table,
          elem(row, 0),
          elem(row, 12),
          value,
          elem(row, 8),
          {:live, cache, nil}
        )

        cache
    end
  end

  defp cache_bytes({:inline, bytes}), do: bytes
  defp cache_bytes({:term, _digest, bytes}), do: bytes

  @doc false
  @spec cache_receipts(Database.t(), [persisted()], Blob.t() | nil) :: :ok
  def cache_receipts(%Database{blob: %Blob{root: root}} = db, entries, %Blob{root: root}) do
    Enum.each(entries, fn entry -> cache_receipt(db, elem(entry, 0), elem(entry, 7)) end)
  end

  def cache_receipts(_db, _entries, _other_store), do: :ok

  defp cache_receipt(%Database{memo_table: table}, key, handle) do
    with digest when is_binary(digest) <- Value.logical_digest(handle),
         [row] <- :ets.lookup(table, key) do
      encoding = elem(row, 8)

      replacement =
        case encoding do
          {:live, {:term, ^digest, _} = cache, _receipt} -> {:live, cache, handle}
          restored -> if Value.logical_digest(restored) == digest, do: handle
        end

      if replacement do
        replace_encoding(table, key, elem(row, 12), elem(row, 1), encoding, replacement)
      end
    end

    :ok
  end

  defp matching_receipt({:live, {:term, digest, _bytes}, receipt}, digest), do: receipt
  defp matching_receipt(_encoding, _digest), do: nil

  defp live_encoding?(nil), do: true
  defp live_encoding?({:live, _cache, _receipt}), do: true
  defp live_encoding?(_restored), do: false

  # Inputs and databases without reverse tracking have no generation token.
  # Their exact value is the guard; derived rows use their unique incarnation.
  defp replace_encoding(table, key, generation, value, expected, replacement) do
    {key_pattern, key_result} = replacement_key(key)

    guards = [
      {:"=:=", {:element, 1, :"$_"}, {:const, key}},
      {:"=:=", :"$11", {:const, expected}}
    ]

    guards = if generation == nil, do: [{:"=:=", :"$1", {:const, value}} | guards], else: guards

    :ets.select_replace(table, [
      {{key_pattern, :"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", :"$11", :"$8", :"$9",
        :"$10", generation}, guards,
       [
         {{key_result, :"$1", :"$2", :"$3", :"$4", :"$5", :"$6", :"$7", {:const, replacement},
           :"$8", :"$9", :"$10", {:const, generation}}}
       ]}
    ])

    :ok
  end

  @doc """
  Inserts persisted entries (`persisted/2`) with their values still
  encoded: each is decoded by the first read that needs it.

  Used by manifest restore. Overwrites entries with the same keys.
  Raises `ArgumentError` for anything that is not a persisted entry.
  """
  @spec restore_persisted(Database.t(), [persisted()]) :: :ok
  def restore_persisted(%Database{memo_table: table} = db, entries) when is_list(entries) do
    rows = persisted_rows(db, entries)

    Dependencies.mutate(db, :all, fn ->
      if db.dependencies do
        for row <- rows do
          Dependencies.publish(db, elem(row, 0), elem(row, 12), elem(row, 5), :restored, fn ->
            :ets.insert(table, row)
          end)
        end
      else
        :ets.insert(table, rows)
      end

      :ok
    end)
  end

  @doc false
  # Only Session's new, unpublished database can use batched installation.
  @spec restore_new(Database.t(), [persisted()]) :: :ok
  def restore_new(%Database{memo_table: table} = db, entries) when is_list(entries) do
    unless :ets.info(table, :size) == 0 do
      raise ArgumentError, "bulk restore requires an empty memo table"
    end

    rows = persisted_rows(db, entries)

    _ =
      Enum.reduce(rows, MapSet.new(), fn row, seen ->
        key = elem(row, 0)

        if MapSet.member?(seen, key),
          do: raise(ArgumentError, "duplicate memo key in bulk restore")

        MapSet.put(seen, key)
      end)

    publications = Enum.map(rows, &{elem(&1, 0), elem(&1, 12), elem(&1, 5)})

    Dependencies.restore_new(db, publications, fn ->
      :ets.insert(table, rows)
      :ok
    end)
  end

  defp persisted_rows(db, entries) do
    Enum.map(entries, fn
      {key, hash, changed_at, verified_at, deps, durability, outputs, encoded, code, blobs} =
          entry ->
        unless persisted?(entry) do
          raise ArgumentError, "not a persisted memo entry: #{inspect(entry, limit: 5)}"
        end

        persist = if is_binary(encoded), do: :inline, else: :blob

        {key, nil, hash, changed_at, verified_at, deps, durability, outputs, encoded, code,
         persist, blobs, if(db.dependencies, do: make_ref())}

      other ->
        raise ArgumentError, "not a persisted memo entry: #{inspect(other, limit: 5)}"
    end)
  end

  @doc "Whether `entry` has the shape of a persisted entry (`persisted/3`)."
  @spec persisted?(term()) :: boolean()
  def persisted?(
        {_key, hash, changed_at, verified_at, deps, durability, outputs, encoded, code, blobs}
      )
      when is_integer(hash) and is_integer(changed_at) and is_integer(verified_at) and
             is_list(deps) and is_atom(durability) and is_list(outputs) and
             (is_binary(code) or is_nil(code)) and is_list(blobs) do
    Value.valid?(encoded)
  end

  def persisted?(_entry), do: false

  @doc """
  Decodes a persisted entry (`persisted/2`) into `{query_key, entry}`,
  for inspecting a manifest without restoring it.
  """
  @spec decode_persisted(persisted(), Blob.t() | nil) :: {query_key(), Entry.t() | :missing}
  def decode_persisted(
        {key, hash, changed_at, verified_at, deps, durability, outputs, encoded, code, blobs},
        store \\ nil
      ) do
    persist = if is_binary(encoded), do: :inline, else: :blob

    tuple =
      {key, nil, hash, changed_at, verified_at, deps, durability, outputs, encoded, code, persist,
       blobs, nil}

    case to_entry(%{blob: store}, tuple) do
      {:ok, entry} -> {key, entry}
      :missing -> {key, :missing}
    end
  end

  # -- Private helpers --

  defp to_tuple(key, %Entry{} = e, generation) do
    {key, e.value, e.hash, e.changed_at, e.verified_at, e.dependencies, e.durability,
     e.output_entities, nil, e.code_version, e.persist, e.blobs, generation}
  end

  defp entry_pairs(db, tuple) do
    case to_entry(db, tuple) do
      {:ok, entry} -> [{elem(tuple, 0), entry}]
      :missing -> []
    end
  end

  defp to_entry(
         db,
         {_key, _value, hash, changed_at, verified_at, deps, durability, output_entities,
          _encoded, code_version, persist, blobs, _generation} = tuple
       ) do
    with {:ok, value} <- value_of(db, tuple) do
      {:ok,
       %Entry{
         value: value,
         hash: hash,
         changed_at: changed_at,
         verified_at: verified_at,
         dependencies: deps,
         durability: durability,
         output_entities: output_entities,
         code_version: code_version,
         persist: persist,
         blobs: blobs
       }}
    end
  end

  defp value_of(db, tuple) do
    case elem(tuple, 8) do
      nil -> {:ok, elem(tuple, 1)}
      {:live, _encoding, _receipt} -> {:ok, elem(tuple, 1)}
      encoded when is_binary(encoded) -> {:ok, decode_value(encoded)}
      handle -> load(db, handle)
    end
  end

  defp load(%{blob: %Blob{} = store}, handle) do
    case Value.load_bytes(store, handle) do
      {:ok, bytes} ->
        try do
          {:ok, decode_value(bytes)}
        rescue
          ArgumentError -> :missing
        end

      :miss ->
        :missing
    end
  end

  defp load(_db_without_store, _digest), do: :missing

  defp encode_value(value), do: :erlang.term_to_binary(value, @value_opts)

  defp decode_value(encoded), do: :erlang.binary_to_term(encoded)
end
