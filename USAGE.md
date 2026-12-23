# Usage

## Querying the Cursor Position

Add `cursor_position: vaxis.Screen.Cursor` to your event union, then request a
report after terminal capability discovery has completed:

```zig
try vx.queryCursorPosition(tty.writer());

// In your event switch:
// .cursor_position => |position| { ... }
```

The event contains zero-based `row` and `col`. Each request increments a shared
counter; each valid report decrements it. Multiple requests can be outstanding.
Incomplete or malformed reports do not consume a request, and legacy F3 parsing
resumes when the counter reaches zero.

Pending requests expire **one second after the last request**, using a monotonic
clock. Expiry is checked lazily when sending a query or parsing a possible report;
there is no timer and no timeout event. New requests extend the idle deadline for
the whole pending batch; responses do not. A query after expiry starts a fresh
batch. Continuous queries can therefore keep the window open.

A legacy F3 sequence identical to a report cannot be distinguished while a
request is pending. Likewise, a late reply after expiry can be interpreted as F3
or consume a newer request; the protocol has no request IDs.

Cursor queries return `error.TerminalQueriesPending` during capability discovery.
Conversely, capability discovery returns `error.CursorPositionQueriesPending`
while cursor queries are outstanding, because both use the same report sequence.

Capability discovery uses cursor position reports itself, to detect explicit
width and scaled text (OSC 66). Those reports are consumed by the parser and are
never delivered as `cursor_position` events. Their requests do not expire while
discovery runs: they end when discovery finishes, on DA1 or on the
`queryTerminal` timeout.

`vaxis.Loop` connects the parser to the counter automatically. For a custom event
loop, initialize the parser with a pointer to your stable Vaxis instance. This is
also what lets discovery detect explicit width and scaled text; without it their
reports parse as F3 key presses:

```zig
var parser: vaxis.Parser = .{
    .cursor_position_requests = &vx.cursor_position_requests,
};
```

When a custom loop receives `cap_da1`, it must call `vx.finishQueries()` before
`vx.enableDetectedFeatures(...)`. That applies what the probes reported and ends
discovery, so cursor queries work again.

## Custom Event Loops

`vaxis.Loop` reads the terminal on a second thread and puts events in a queue. To
use another event library, write a loop that does these steps:

1. Initialize one `vaxis.Parser` with a pointer to `vx.cursor_position_requests`.
   Keep it between reads, because it holds partial sequences.
2. Read bytes from the TTY and pass them to `parser.parse`. Advance by
   `result.n`. When `result.n` is 0, the sequence is incomplete. Keep those bytes
   and put the next read after them.
3. Pass each event to `vaxis.loop.handleEventGeneric`. It records the terminal's
   features in `vx`. For each tag that your `Event` type has, it calls your loop's
   `postEvent`.
4. Send the queries with `vx.queryTerminalSend`. After you handle the `cap_da1`
   event, call `vx.enableDetectedFeatures`.
5. Get the first size from `tty.getWinsize`. For later sizes, install a handler
   with `Tty.notifyWinsize`. The handler runs on another thread, so only wake your
   loop from it.

On macOS, `poll` and `kqueue` don't work with `/dev/tty`, which `Tty` opens. Wait
for input on stdin if it is the terminal, or read the TTY on another thread.

[examples/custom_loop.zig](examples/custom_loop.zig) is a complete loop on one
thread. Run it with:

```console
zig build example -Dexample=custom_loop
```

Your loop must also do the work that `vxfw.App` does, for each feature that you
use:

- Call `vx.setPasteAllocator` before you turn on bracketed paste or read the
  clipboard. Free the text of `paste` events. Call `deinit` on `clipboard` events.
- Pass `clipboard_write` events to `vx.handleClipboardWrite`.
- Pass `graphics_reply` events to `vx.handleGraphicsReply`. Draw a new frame when
  it returns true.
- Pass `color_report` events to `vx.recordColor` if you use `vaxis.Palette`.
