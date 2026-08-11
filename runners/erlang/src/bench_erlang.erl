-module(bench_erlang).
-moduledoc """
The Erlang PostgreSQL clients, behind the runner protocol.

A request arrives as JSON on standard input and an answer leaves as JSON on
standard output, which is all the orchestrator knows about any language. What is
language specific - how a statement is prepared, what a row decodes to, how a
pool is asked for a connection - lives here, where somebody who knows the client
can read it and say it is wrong.

Each client gets the mode it actually has. `pgo` prepares every statement and
cannot be told not to, so it has no `unnamed` number and no `simple` one; saying
so is better than approximating it with something it does not do.
""".

-export([main/1]).

-define(WARMUP, 200).

-doc "Read the request, answer it, and stop.".
-spec main([string()]) -> ok.
main([Client]) ->
    Request = thoas:decode(read()),
    {ok, Decoded} = Request,
    Answer = answer(list_to_atom(Client), Decoded),
    io:format("~s~n", [thoas:encode(Answer#{client => list_to_binary(Client)})]),
    ok.

-spec answer(atom(), map()) -> map().
answer(Client, #{~"command" := ~"version"}) ->
    #{version => version(Client)};
answer(Client, #{~"command" := ~"corpus", ~"corpus" := Corpus} = Request) ->
    Connection = connection(Request),
    Session = open(Client, Connection),
    Results = [checked(Client, Session, Case) || Case <- Corpus],
    ok = close(Client, Session),
    #{results => Results};
answer(Client, #{~"command" := ~"bench", ~"workload" := Workload} = Request) ->
    Connection = connection(Request),
    case supported(Client, maps:get(~"mode", Workload)) of
        false ->
            #{skipped => <<(atom_to_binary(Client))/binary, " has no such path">>};
        true ->
            Session = open(Client, Connection),
            Warmed = repeat(Client, Session, Workload, ?WARMUP, []),
            {Samples, Used} = timed(Client, Warmed, Workload, iterations(Workload), []),
            ok = close(Client, Used),
            #{samples => Samples}
    end.

%%----------------------------------------------------------------------
%% The workloads
%%----------------------------------------------------------------------

-spec supported(atom(), binary()) -> boolean().
supported(pgo, ~"simple") -> false;
supported(pgo, ~"unnamed") -> false;
supported(_Client, _Mode) -> true.

-spec iterations(map()) -> pos_integer().
iterations(Workload) ->
    maps:get(~"iterations", Workload, 500).

-spec timed(atom(), term(), map(), non_neg_integer(), [float()]) -> {[float()], term()}.
timed(_Client, Session, _Workload, 0, Samples) ->
    {Samples, Session};
timed(Client, Session, Workload, Remaining, Samples) ->
    Started = erlang:monotonic_time(microsecond),
    Next = once(Client, Session, Workload),
    Elapsed = erlang:monotonic_time(microsecond) - Started,
    timed(Client, Next, Workload, Remaining - 1, [Elapsed | Samples]).

-spec repeat(atom(), term(), map(), non_neg_integer(), []) -> term().
repeat(_Client, Session, _Workload, 0, _Acc) ->
    Session;
repeat(Client, Session, Workload, Remaining, Acc) ->
    repeat(Client, once(Client, Session, Workload), Workload, Remaining - 1, Acc).

-spec once(atom(), term(), map()) -> term().
once(Client, Session, #{~"mode" := ~"concurrent"} = Workload) ->
    Workers = maps:get(~"workers", Workload, 8),
    concurrently(Client, Session, Workload, Workers),
    Session;
once(minato, Conn, Workload) ->
    Sql = maps:get(~"sql", Workload),
    Params = params(Workload),
    Answer =
        case maps:get(~"mode", Workload) of
            ~"simple" -> minato_query:simple(Conn, Sql);
            ~"unnamed" -> minato_query:query(Conn, Sql, Params);
            ~"prepared" -> minato_query:cached(Conn, Sql, Params)
        end,
    threaded(Answer);
once(pgo, Pool, Workload) ->
    _ = pgo:query(maps:get(~"sql", Workload), params(Workload), #{pool => Pool}),
    Pool;
once(epgsql, #{conn := Conn, statements := Statements} = Session, Workload) ->
    Sql = binary_to_list(maps:get(~"sql", Workload)),
    _ =
        case maps:get(~"mode", Workload) of
            ~"simple" -> epgsql:squery(Conn, Sql);
            ~"unnamed" -> epgsql:equery(Conn, Sql, params(Workload));
            ~"prepared" ->
                Statement = maps:get(maps:get(~"sql", Workload), Statements),
                epgsql:prepared_query(Conn, Statement, params(Workload))
        end,
    Session.

-spec threaded(term()) -> term().
threaded({ok, _Result, Conn}) -> Conn;
threaded({error, Reason, Conn}) -> error({query_failed, Reason, Conn});
threaded({error, Reason}) -> error({query_failed, Reason}).

-spec concurrently(atom(), term(), map(), pos_integer()) -> ok.
concurrently(Client, Session, Workload, Workers) ->
    Parent = self(),
    Running = [
        spawn(fun() -> Parent ! {done, self(), concurrent(Client, Session, Workload, N)} end)
     || N <- lists:seq(1, Workers)
    ],
    joined(Running).

-spec concurrent(atom(), term(), map(), pos_integer()) -> ok.
concurrent(minato, _Session, Workload, _N) ->
    _ = minato:query(bench_pool, maps:get(~"sql", Workload), params(Workload)),
    ok;
concurrent(pgo, Pool, Workload, _N) ->
    _ = pgo:query(maps:get(~"sql", Workload), params(Workload), #{pool => Pool}),
    ok;
concurrent(epgsql, #{pool := Pool}, Workload, N) ->
    Conn = lists:nth(N, Pool),
    _ = epgsql:equery(Conn, binary_to_list(maps:get(~"sql", Workload)), params(Workload)),
    ok.

-spec joined([pid()]) -> ok.
joined([]) ->
    ok;
joined([Pid | Rest]) ->
    receive
        {done, Pid, _Answer} -> joined(Rest)
    after 30000 -> error({worker_timeout, Pid})
    end.

-spec params(map()) -> [term()].
params(Workload) ->
    [param(Param) || Param <- maps:get(~"params", Workload, [])].

-spec param(term()) -> term().
param(Param) when is_binary(Param) -> Param;
param(Param) -> Param.

%%----------------------------------------------------------------------
%% The corpus
%%----------------------------------------------------------------------

-spec checked(atom(), term(), map()) -> map().
checked(Client, Session, #{~"sql" := Sql} = Case) ->
    Got = canonical(rows(Client, Session, Sql)),
    Expected = maps:get(~"expect", Case),
    #{sql => Sql, got => Got, ok => Got =:= Expected}.

-spec rows(atom(), term(), binary()) -> [[term()]].
rows(minato, Conn, Sql) ->
    {ok, #{rows := Rows}, _Read} = minato_query:query(Conn, Sql, []),
    [tuple_to_list(Row) || Row <- Rows];
rows(pgo, Pool, Sql) ->
    #{rows := Rows} = pgo:query(Sql, [], #{pool => Pool}),
    [tuple_to_list(Row) || Row <- Rows];
rows(epgsql, #{conn := Conn}, Sql) ->
    {ok, _Columns, Rows} = epgsql:equery(Conn, binary_to_list(Sql), []),
    [tuple_to_list(Row) || Row <- Rows].

-spec canonical(term()) -> term().
canonical(Rows) when is_list(Rows) -> [canonical(Value) || Value <- Rows];
canonical(null) -> null;
canonical(undefined) -> null;
canonical(true) -> true;
canonical(false) -> false;
canonical({Y, M, D}) when is_integer(Y), is_integer(M), is_integer(D) -> date(Y, M, D);
canonical(Value) when is_binary(Value) -> text_or_bytes(Value);
canonical(Value) when is_integer(Value), abs(Value) > 9007199254740991 ->
    integer_to_binary(Value);
canonical(Value) -> Value.

-spec date(integer(), integer(), integer()) -> binary().
date(Y, M, D) ->
    iolist_to_binary(io_lib:format("date:~4..0b-~2..0b-~2..0b", [Y, M, D])).

-spec text_or_bytes(binary()) -> binary().
text_or_bytes(Value) ->
    case unicode:characters_to_binary(Value) of
        Value -> Value;
        _NotText -> <<"base64:", (base64:encode(Value))/binary>>
    end.

%%----------------------------------------------------------------------
%% Opening and closing
%%----------------------------------------------------------------------

-spec connection(map()) -> map().
connection(#{~"connection" := Connection}) ->
    Connection.

-spec open(atom(), map()) -> term().
open(minato, Connection) ->
    {ok, _Started} = application:ensure_all_started(minato),
    Opts = #{
        host => binary_to_list(maps:get(~"host", Connection)),
        port => maps:get(~"port", Connection),
        user => maps:get(~"user", Connection),
        password => maps:get(~"password", Connection),
        database => maps:get(~"database", Connection)
    },
    _ = minato:start_pool(bench_pool, #{size => 8, min_size => 8, connection => Opts}),
    {ok, Conn} = minato_conn:connect(Opts),
    Conn;
open(pgo, Connection) ->
    {ok, _Started} = application:ensure_all_started(pgo),
    Opts = #{
        host => binary_to_list(maps:get(~"host", Connection)),
        port => maps:get(~"port", Connection),
        user => binary_to_list(maps:get(~"user", Connection)),
        password => binary_to_list(maps:get(~"password", Connection)),
        database => binary_to_list(maps:get(~"database", Connection)),
        pool_size => 8,
        decode_opts => [return_rows_as_maps, column_name_as_atom]
    },
    {ok, _Pid} = pgo:start_pool(bench_pgo, Opts#{decode_opts => []}),
    bench_pgo;
open(epgsql, Connection) ->
    {ok, _Started} = application:ensure_all_started(epgsql),
    Opts = #{
        host => binary_to_list(maps:get(~"host", Connection)),
        port => maps:get(~"port", Connection),
        username => binary_to_list(maps:get(~"user", Connection)),
        password => binary_to_list(maps:get(~"password", Connection)),
        database => binary_to_list(maps:get(~"database", Connection))
    },
    {ok, Conn} = epgsql:connect(Opts),
    Pool = [element(2, epgsql:connect(Opts)) || _N <- lists:seq(1, 8)],
    #{conn => Conn, pool => Pool, statements => prepared(Conn)}.

-spec prepared(term()) -> #{binary() => term()}.
prepared(Conn) ->
    Spec = thoas:decode(read_spec()),
    {ok, #{~"workloads" := Workloads}} = Spec,
    #{
        maps:get(~"sql", Workload) => element(2, epgsql:parse(Conn, name(Workload), binary_to_list(maps:get(~"sql", Workload)), []))
     || Workload <- Workloads, maps:get(~"mode", Workload) =:= ~"prepared"
    }.

-spec name(map()) -> string().
name(Workload) ->
    binary_to_list(<<"bench_", (maps:get(~"name", Workload))/binary>>).

-spec close(atom(), term()) -> ok.
close(minato, Conn) ->
    minato_conn:close(Conn);
close(pgo, _Pool) ->
    ok;
close(epgsql, #{conn := Conn, pool := Pool}) ->
    _ = [epgsql:close(Each) || Each <- Pool],
    epgsql:close(Conn).

%%----------------------------------------------------------------------
%% Which build answered
%%----------------------------------------------------------------------

-spec version(atom()) -> binary().
version(Client) ->
    _ = application:load(Client),
    case application:get_key(Client, vsn) of
        {ok, Vsn} -> unicode:characters_to_binary(Vsn);
        undefined -> ~"unknown"
    end.

%%----------------------------------------------------------------------
%% Standard input
%%----------------------------------------------------------------------

-spec read() -> binary().
read() ->
    read(<<>>).

-spec read(binary()) -> binary().
read(Acc) ->
    case io:get_line("") of
        eof -> Acc;
        {error, _Reason} -> Acc;
        Line -> read(<<Acc/binary, (unicode:characters_to_binary(Line))/binary>>)
    end.

-spec read_spec() -> binary().
read_spec() ->
    {ok, Bytes} = file:read_file("../../spec/workloads.json"),
    Bytes.
