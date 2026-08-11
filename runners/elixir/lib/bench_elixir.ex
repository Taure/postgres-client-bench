defmodule BenchElixir do
  @moduledoc """
  Postgrex, behind the runner protocol.

  A request arrives as JSON on standard input and an answer leaves as JSON on
  standard output, which is all the orchestrator knows about any language.

  Postgrex reaches the server through the extended protocol whatever it is
  asked, so it has no `simple` number; saying so is better than approximating
  it with something it does not do.
  """

  @warmup 200
  @biggest_json_integer 9_007_199_254_740_991

  def main(_argv) do
    request = IO.read(:stdio, :eof) |> JSON.decode!()
    answer = answer(request["command"], request) |> Map.put(:client, "postgrex")
    IO.puts(JSON.encode!(answer))
  end

  defp answer("version", _request) do
    %{version: to_string(Application.spec(:postgrex, :vsn))}
  end

  defp answer("corpus", request) do
    conn = open(request["connection"], [])

    results =
      Enum.map(request["corpus"], fn item ->
        got = rows(conn, item["sql"])
        %{sql: item["sql"], got: got, ok: got == item["expect"]}
      end)

    %{results: results}
  end

  defp answer("bench", %{"workload" => %{"mode" => "simple"}}) do
    %{skipped: "postgrex has no simple query path"}
  end

  defp answer("bench", request) do
    workload = request["workload"]
    %{"sql" => sql, "mode" => mode, "iterations" => iterations} = workload
    params = Map.get(workload, "params", [])

    once = once(request["connection"], mode, sql, params, workload)
    %{samples: timed(once, iterations)}
  end

  defp once(connection, "concurrent", sql, params, workload) do
    workers = Map.get(workload, "workers", 8)
    conns = Enum.map(1..workers, fn _ -> open(connection, []) end)

    fn ->
      conns
      |> Enum.map(&Task.async(fn -> Postgrex.query!(&1, sql, params) end))
      |> Task.await_many(30_000)
    end
  end

  defp once(connection, mode, sql, params, _workload) do
    conn = open(connection, prepare: prepare(mode))
    fn -> Postgrex.query!(conn, sql, params) end
  end

  # Postgrex keeps a prepared statement per connection by default. `unnamed` is
  # the same client told not to, which is the only way it parses again.
  defp prepare("unnamed"), do: :unnamed
  defp prepare(_mode), do: :named

  defp timed(once, iterations) do
    Enum.each(1..@warmup, fn _ -> once.() end)

    Enum.map(1..iterations, fn _ ->
      started = System.monotonic_time(:nanosecond)
      once.()
      (System.monotonic_time(:nanosecond) - started) / 1000
    end)
  end

  defp open(connection, options) do
    {:ok, conn} =
      Postgrex.start_link(
        [
          hostname: connection["host"],
          port: connection["port"],
          database: connection["database"],
          username: connection["user"],
          password: connection["password"]
        ] ++ options
      )

    conn
  end

  defp rows(conn, sql) do
    case Postgrex.query(conn, sql, []) do
      {:ok, %Postgrex.Result{rows: rows}} -> Enum.map(rows || [], &Enum.map(&1, fn v -> canonical(v) end))
      {:error, error} -> %{error: Exception.message(error)}
    end
  end

  # The canonical form every runner reduces to, so that a difference in the gate
  # is a difference in the client rather than in the language.
  defp canonical(nil), do: nil
  defp canonical(value) when is_boolean(value), do: value
  defp canonical(%Date{} = value), do: "date:" <> Date.to_iso8601(value)
  defp canonical(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp canonical(value) when is_list(value), do: Enum.map(value, &canonical/1)

  defp canonical(value) when is_integer(value) and abs(value) > @biggest_json_integer,
    do: Integer.to_string(value)

  defp canonical(value) when is_binary(value) do
    if String.valid?(value), do: value, else: "base64:" <> Base.encode64(value)
  end

  defp canonical(value), do: value
end
