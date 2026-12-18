-module(rebar_service).
-behaviour(application).
-behaviour(supervisor).
-export([start/2, stop/1, init/1]).
-export([start_https/0, serve/0]).

start(_Type, _Args) ->
    supervisor:start_link(?MODULE, []).

stop(_State) ->
    ok.

init([]) ->
    Child = #{id => https, start => {?MODULE, start_https, []}},
    {ok, {{one_for_one, 1, 5}, [Child]}}.

start_https() ->
    proc_lib:start_link(?MODULE, serve, []).

serve() ->
    % Exercise the legacy provider as well as the TLS stack.
    <<16#a448017aaf21d8525fc10ae87aa6729d:128>> = crypto:hash(md4, <<"abc">>),
    {ok, Listener} = ssl:listen(0, [
        {ip, {127, 0, 0, 1}},
        {active, false},
        {packet, http_bin},
        binary,
        {certfile, os:getenv("TINFOIL_TEST_CERT")},
        {keyfile, os:getenv("TINFOIL_TEST_KEY")}
    ]),
    {ok, {_, Port}} = ssl:sockname(Listener),
    {ok, Message} = application:get_env(rebar_service, message),
    io:format("relx ready ~s ~B ~s~n", [os:getpid(), Port, Message]),
    proc_lib:init_ack({ok, self()}),
    accept(Listener, Message).

accept(Listener, Message) ->
    {ok, Transport} = ssl:transport_accept(Listener),
    case ssl:handshake(Transport, 5000) of
        {ok, Socket} ->
            reply(Socket, Message),
            ssl:close(Socket);
        {error, _} ->
            ssl:close(Transport)
    end,
    accept(Listener, Message).

reply(Socket, Message) ->
    case ssl:recv(Socket, 0, 5000) of
        {ok, {http_request, 'GET', {abs_path, <<"/">>}, _Version}} ->
            case read_headers(Socket) of
                ok ->
                    Body = iolist_to_binary([<<"hello from Erlang TLS: ">>, Message, <<"\n">>]),
                    ssl:send(Socket, [
                        <<"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n">>,
                        <<"Connection: close\r\nContent-Length: ">>,
                        integer_to_binary(byte_size(Body)), <<"\r\n\r\n">>, Body
                    ]);
                closed ->
                    ok
            end;
        _ ->
            ok
    end.

read_headers(Socket) ->
    case ssl:recv(Socket, 0, 5000) of
        {ok, http_eoh} -> ok;
        {ok, {http_header, _, _, _, _}} -> read_headers(Socket);
        _ -> closed
    end.
