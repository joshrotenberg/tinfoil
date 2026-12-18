defmodule ExqliteDemo.CLI do
  alias Exqlite.Sqlite3

  def main([]) do
    {:ok, db} = Sqlite3.open(":memory:")

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE items (price INTEGER NOT NULL);
      INSERT INTO items VALUES (19), (23);
      """)

    {:ok, query} = Sqlite3.prepare(db, "SELECT count(*), sum(price) FROM items")
    {:row, [2, 42]} = Sqlite3.step(db, query)
    :done = Sqlite3.step(db, query)
    :ok = Sqlite3.release(db, query)
    :ok = Sqlite3.close(db)
    IO.puts("exqlite rows=2 sum=42")
  end
end
