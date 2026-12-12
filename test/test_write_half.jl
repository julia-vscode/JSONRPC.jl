@testitem "A dead write task marks the endpoint errored" begin
    # The write half can die on its own — the read half never learns about it. Before this
    # was fixed the endpoint went on reporting `status_running`, so callers that guard their
    # sends on `isopen` kept writing into a connection that could no longer deliver, and the
    # `TransportError` describing the real failure was never raised.
    pipe_in = Base.BufferStream()
    pipe_out = IOBuffer()
    close(pipe_out)  # every write from now on throws

    endpoint = JSONRPC.JSONRPCEndpoint(pipe_in, pipe_out)
    JSONRPC.start(endpoint)
    @test endpoint.status == JSONRPC.status_running

    JSONRPC.send_notification(endpoint, "somemethod", nothing)
    wait(endpoint.write_task)  # the task catches, so this returns rather than throwing

    @test endpoint.status == JSONRPC.status_errored
    @test !isopen(endpoint)
    @test endpoint.err isa JSONRPC.TransportError

    # And the next send reports *that*, rather than the `InvalidStateException` from the
    # queue the dying write task closed behind it.
    err = try
        JSONRPC.send_notification(endpoint, "somemethod", nothing)
        nothing
    catch ex
        ex
    end
    @test err isa JSONRPC.TransportError

    close(pipe_in)
    close(endpoint)
end

@testitem "flush waits for the last transport write" begin
    # Hold the transport at flush, after the writer has taken the last message.
    struct GatedOutput <: IO
        buffer::IOBuffer
        entered::Channel{Nothing}
        release::Channel{Nothing}
    end
    Base.unsafe_write(io::GatedOutput, p::Ptr{UInt8}, n::UInt) = Base.unsafe_write(io.buffer, p, n)
    function Base.flush(io::GatedOutput)
        put!(io.entered, nothing)
        take!(io.release)
    end

    output = GatedOutput(IOBuffer(), Channel{Nothing}(1), Channel{Nothing}(1))
    endpoint = JSONRPC.JSONRPCEndpoint(Base.BufferStream(), output)
    JSONRPC.start(endpoint)
    try
        JSONRPC.send_notification(endpoint, "ping", nothing)
        @test timedwait(() -> isready(output.entered), 10.0) === :ok
        @test !isready(endpoint.out_msg_queue)

        started = Channel{Nothing}(1)
        waiter = @async begin
            put!(started, nothing)
            flush(endpoint)
        end
        take!(started)
        @test !istaskdone(waiter)

        put!(output.release, nothing)
        @test timedwait(() -> istaskdone(waiter), 10.0) === :ok
        @test istaskdone(waiter) && fetch(waiter) === nothing
        @test occursin("ping", String(take!(output.buffer)))
    finally
        close(output.release)
        close(endpoint.pipe_in)
        close(endpoint)
    end
end

@testitem "outbound_backlog reports undelivered messages" begin
    # The outbound queue is unbounded, so a peer that stops reading never makes a send fail.
    # This is the only signal that anything is wrong.
    endpoint = JSONRPC.JSONRPCEndpoint(Base.BufferStream(), Base.BufferStream())

    backlog = JSONRPC.outbound_backlog(endpoint)
    @test backlog.queued == 0
    @test backlog.blocked_seconds == 0.0

    # Not started, so nothing drains the queue — the same shape a blocked write task leaves.
    put!(endpoint.out_msg_queue, "one")
    put!(endpoint.out_msg_queue, "two")

    backlog = JSONRPC.outbound_backlog(endpoint)
    @test backlog.queued == 2
    @test backlog.blocked_seconds == 0.0
end

@testitem "get_next_message does not leak registrations onto its tokens" begin
    using CancellationTokens

    caller_source = CancellationTokens.CancellationTokenSource()
    caller_token = CancellationTokens.get_token(caller_source)

    endpoint = JSONRPC.JSONRPCEndpoint(Base.BufferStream(), Base.BufferStream())
    JSONRPC.start(endpoint)

    # Reaching into CancellationTokens to count registrations is the only way to observe
    # this; skip rather than fail if the field is ever renamed.
    if isdefined(caller_source, :_callbacks)
        baseline_caller = length(caller_source._callbacks)
        baseline_endpoint = length(endpoint.endpoint_cancellation_source._callbacks)

        for i in 1:50
            put!(endpoint.in_msg_queue, JSONRPC.Request("somemethod", nothing, nothing, nothing))
            msg = JSONRPC.get_next_message(endpoint, token=caller_token)
            @test msg.method == "somemethod"
        end

        # One linked source per message used to leave a callback on each parent behind.
        @test length(caller_source._callbacks) == baseline_caller
        @test length(endpoint.endpoint_cancellation_source._callbacks) == baseline_endpoint
    end

    close(endpoint.pipe_in)
    close(endpoint)
end

@testitem "get_next_message still honours both of its tokens" begin
    using CancellationTokens

    # The hand-rolled linking has to behave exactly like the combined source it replaced.
    for cancel_the_caller in (true, false)
        caller_source = CancellationTokens.CancellationTokenSource()
        caller_token = CancellationTokens.get_token(caller_source)

        endpoint = JSONRPC.JSONRPCEndpoint(Base.BufferStream(), Base.BufferStream())
        JSONRPC.start(endpoint)

        waiter = @async try
            JSONRPC.get_next_message(endpoint, token=caller_token)
            nothing
        catch err
            err
        end

        sleep(0.2)
        if cancel_the_caller
            CancellationTokens.cancel(caller_source)
        else
            CancellationTokens.cancel(endpoint.endpoint_cancellation_source)
        end

        err = fetch(waiter)
        if cancel_the_caller
            @test err isa CancellationTokens.OperationCanceledException
        else
            @test err isa JSONRPC.TransportError
        end

        close(endpoint.pipe_in)
        close(endpoint)
    end
end

@testitem "A clean close does not record a write error" begin
    using CancellationTokens

    # `close(endpoint)` cancels the endpoint token and drops the pipe, and that can land
    # while a write is still in flight. It must not leave a `TransportError` behind:
    # `send_request` reports `endpoint.err` in preference to "Endpoint closed", so a
    # spurious one turns a clean shutdown into a bogus transport failure.
    #
    # A closed `IOBuffer` raises `ArgumentError` on write, which is the shape Julia 1.0
    # produces for a closed stream (later versions raise `IOError` there). That is how this
    # slipped past a guard that only looked for `IOError`, and using an `IOBuffer` here
    # reproduces it on every version rather than only on the one that surfaced it.
    pipe_in = Base.BufferStream()
    pipe_out = IOBuffer()
    close(pipe_out)

    endpoint = JSONRPC.JSONRPCEndpoint(pipe_in, pipe_out)
    JSONRPC.start(endpoint)

    # Stand in for a `close(endpoint)` already under way.
    CancellationTokens.cancel(endpoint.endpoint_cancellation_source)

    JSONRPC.send_notification(endpoint, "somemethod", nothing)
    wait(endpoint.write_task)

    @test endpoint.err === nothing

    close(pipe_in)
    close(endpoint)
end

@testitem "close releases the write monitor after a peer-initiated EOF" begin
    # The write monitor is a *repeating* timer, and `close(endpoint)` is its only owner —
    # nothing else ever releases it. `close` used to return early on
    # `status == status_closed`, but that status is not its own: the read task's `finally`
    # sets it whenever the peer disconnects first. So an endpoint whose peer went away
    # before it was closed leaked the timer (a live uv handle), its outbound queue and its
    # write task — enough to make precompilation of a package that exercises an endpoint
    # pair in its workload fail with "waiting for IO to finish: timer ...".
    pipe_in = Base.BufferStream()
    pipe_out = Base.BufferStream()

    endpoint = JSONRPC.JSONRPCEndpoint(pipe_in, pipe_out)
    JSONRPC.start(endpoint)
    @test endpoint.write_monitor isa Timer

    # The peer drops the connection. A clean EOF, so the read task records no error.
    close(pipe_in)
    wait(endpoint.read_task)
    @test endpoint.err === nothing
    @test endpoint.status == JSONRPC.status_closed  # set by the read task, not by `close`

    close(endpoint)
    @test endpoint.write_monitor === nothing
    @test !isopen(endpoint.out_msg_queue)
    @test istaskdone(endpoint.write_task)
    @test endpoint.status == JSONRPC.status_closed

    close(endpoint)  # still idempotent
    @test endpoint.write_monitor === nothing

    close(pipe_out)
end

@testitem "send_request does not leak registrations onto its tokens" setup=[NamedPipes] begin
    using CancellationTokens

    # Same defect as the `get_next_message` one below/above: a linked source built per call,
    # whose parent registrations are never given back. Only reachable when a `client_token` is
    # passed, so it leaks per request rather than per inbound message — but it is the same bug.
    socket1, socket2 = NamedPipes.get_named_pipe()

    request_type = JSONRPC.RequestType("echo", Nothing, String)

    server = JSONRPC.JSONRPCEndpoint(socket1, socket1)
    client = JSONRPC.JSONRPCEndpoint(socket2, socket2)

    msg_dispatcher = JSONRPC.MsgDispatcher()
    msg_dispatcher[request_type] = (conn, params, token) -> "hello"

    JSONRPC.start(server)
    JSONRPC.start(client)

    server_task = @async try
        for msg in server
            JSONRPC.dispatch_msg(server, msg_dispatcher, msg)
        end
    catch
    end

    client_source = CancellationTokens.CancellationTokenSource()
    client_token = CancellationTokens.get_token(client_source)

    # Reaching into CancellationTokens to count registrations is the only way to observe this;
    # skip rather than fail if the field is ever renamed.
    if isdefined(client_source, :_callbacks)
        # One warm-up request first, so any one-off registrations are already in the baseline.
        @test JSONRPC.send(client, request_type, nothing; client_token=client_token) == "hello"

        baseline_client = length(client_source._callbacks)
        baseline_endpoint = length(client.endpoint_cancellation_source._callbacks)

        for i in 1:20
            @test JSONRPC.send(client, request_type, nothing; client_token=client_token) == "hello"
        end

        @test length(client_source._callbacks) == baseline_client
        @test length(client.endpoint_cancellation_source._callbacks) == baseline_endpoint
    end

    close(client)
    close(socket2)
    close(server)
    close(socket1)
end
