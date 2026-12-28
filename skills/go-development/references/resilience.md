<!-- SPDX-License-Identifier: CC-BY-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Lufox Digital GmbH -->

# Resilience Patterns in Go

For scheduled jobs, retry-with-backoff, circuit breaker, and timeout
wrappers are built into go-cron — don't hand-roll them. See
`references/cron-scheduling.md` § Resilience Wrappers (`RetryWithBackoff`,
`RetryOnError`, `CircuitBreaker`) and § Concurrency Wrappers (`Timeout`,
`TimeoutWithContext`).

Outside the job scheduler (HTTP clients, background workers), exponential
backoff, circuit breakers, graceful shutdown, rate limiting, and health
checks are standard patterns backed by well-known libraries
(`golang.org/x/time/rate` for rate limiting; `context` + `sync.WaitGroup` +
`os/signal` for graceful shutdown) — no Lufox-specific convention
beyond what's documented in `references/cron-scheduling.md`. The section below
covers a case that these libraries do not solve: a connection pool with a
maximum and a server that stops answering.

## A Dial That Blocks Other Callers

A bounded pool has a gap when a server accepts a connection and never answers:
the dial holds a place until its own timeout. When the outage is over, a caller
still waits for that place and can fail, although the server is healthy.

End such a dial early, but only when a caller waits for its place, and only the
dials that the pool made itself. The dial of another caller has its own context.

**Put the timer on the dial.** The obvious solution is a timer in the `select` of
the waiting caller. It breaks the order of the callers: goroutines that wait on
one channel are served in the order in which they started to wait, and a
goroutine that leaves the `select` and enters it again goes to the end. In a test
with two waiting goroutines, the first one got the place in 50 of 50 runs. When
it left the `select` once, it got the place in 0 of 50.

```go
type fill struct {
    cancel  context.CancelFunc // ends the whole opening, see below
    started time.Time
    limit   *time.Timer
}

// Under the lock of the pool, when a caller finds no place:
if f.limit == nil {
    f.limit = time.AfterFunc(patience-time.Since(f.started), f.cancel)
}
```

When the dial has ended, stop the timer under the lock of the pool
(`if f.limit != nil { f.limit.Stop() }`; it is nil when no caller waited). In this sample the limit stays when the caller
gives up before the timer fires, so it can end a dial that nobody waits for any
more. The next refill repeats that dial. To avoid it, count the waiting callers.
When the last one leaves, stop the timer and set `f.limit` to nil, under the lock
of the pool, so that the next caller starts a new one.

**The cancel must reach the step that waits.** Neither `DialURL` nor `Bind` of
go-ldap v3.4.15 takes a context, and a cancelled context alone leaves them
waiting. Protect both, for `ldap://` and for `ldaps://`.

**`Bind`:** a silent server can accept the connection, or complete the TLS
handshake, and then never answer. Close the connection when the context ends:

```go
closed := make(chan struct{})
stop := context.AfterFunc(ctx, func() {
    defer close(closed)
    _ = conn.Close()
})
err := conn.Bind(user, password)
if !stop() { // the context has ended, and the connection is closed or closing
    <-closed
    return ctx.Err()
}
return err
```

Check the result of `stop`. The context can end in the moment in which `Bind`
succeeds; without the check, the caller gets a connection that is about to be
closed.

**`DialURL`:** the TCP connect and, with `ldaps://`, the TLS handshake can wait
here, and there is no connection yet that you can close. Run `DialURL` in a
goroutine of its own and stop waiting when the context ends. The goroutine ends
with the timeout of the dialer (`ldap.DialWithDialer`), and it must close a
connection that arrives after nobody waits any more.

**A limit that follows a measured time uses the shortest time so far.** While
callers wait, a fixed limit ends every background dial to a server that is slow
and healthy. The time of the last dial is wrong too: an outage makes a dial
longer, and the limit is then too long in the next outage. An outage never makes
a successful dial shorter. Measure only dials that opened a connection, because a
refused one fails in less than a millisecond.

```go
patience := max(3*time.Second, 2*p.fastestOpen)
```

The price of the shortest time is that the limit never rises. When a healthy
server gets slow for good, so that a dial takes more than 3 seconds and more than
twice the shortest time, no background dial finishes while callers wait. The
callers then dial themselves, and the pool fills when nobody waits.

A limit that depends on the time that the caller has left ends dials that are
about to succeed.
