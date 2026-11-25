defmodule Roux.Test.RemovalQueries do
  @moduledoc false
  # The graph of the removal model (`Roux.RemovalModelTest`): inputs that
  # come and go, readers that take an absent input for a default, one that
  # takes it for an error, a reader whose dependencies move, and values
  # coarse enough that an edit often leaves them where they were.
  use Roux.Query

  @keys [:a, :b, :c]

  definput :rsrc, durability: :medium
  definput :rsel, durability: :medium
  definput :rfile, durability: :medium

  @doc "The keys every keyed query of the graph is asked for."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc "The key after `key`, around the ring."
  @spec next(atom()) :: atom()
  def next(:a), do: :b
  def next(:b), do: :c
  def next(:c), do: :a

  defquery :r_leaf, key: key do
    div(Roux.Runtime.input(db, :rsrc, key, default: 0), 2)
  end

  defquery :r_strict, key: key do
    {:ok, div(Roux.Runtime.input!(db, :rsrc, key), 4)}
  end

  defquery :r_file, key: key do
    case Roux.Runtime.input(db, :rfile, key, default: nil) do
      nil -> :none
      %{hash: content} -> div(byte_size(content), 2)
    end
  end

  defquery :r_pair, key: key do
    min(Roux.Runtime.query(db, :r_leaf, key), Roux.Runtime.query(db, :r_leaf, next(key)))
  end

  defquery :r_pick, key: key do
    target = Roux.Runtime.input(db, :rsel, key, default: :a)
    Roux.Runtime.query(db, :r_leaf, target)
  end

  defquery :r_total, key: key do
    # The readers of inputs first: when one of them has moved, this query
    # executes, and demands the pairs before anything has validated them.
    stricts = for each <- @keys, do: Roux.Runtime.query(db, :r_strict, each)
    files = for each <- @keys, do: Roux.Runtime.query(db, :r_file, each)
    pairs = for each <- @keys, do: Roux.Runtime.query(db, :r_pair, each)

    {Enum.sum(pairs) > 1, Roux.Runtime.query(db, :r_pick, key) > 0,
     Enum.count(stricts, &match?({:ok, _}, &1)), Enum.count(files, &(&1 != :none))}
  end
end

defmodule Roux.Test.RemovalEntities do
  @moduledoc false
  # Registers an entity type and nothing else: a database with one
  # validates without reverse dependencies (`Roux.Dependencies`).
  use Roux.Query

  defentity(Roux.Test.SampleEntity)
end
