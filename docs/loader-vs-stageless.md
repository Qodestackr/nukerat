# macOS Go: loader and stageless, as implemented

This is a source-reading guide to `implants/mac/loader` and `implants/mac/stageless`. It separates facts visible in the checked-in code from possible design explanations. When the code does not say why a behavior exists, this guide says so instead of guessing.

## The short version

- **Loader:** a small program that selects its configured routine. In the HTTP path it repeatedly fetches a response until it can pass non-empty bytes to the stage runner. The stage runner attempts to run those bytes as an app bundle or executable. The loader routine then returns.
- **Stageless:** a larger program with its own task dispatcher and HTTP/HTTPS/TCP routine loops. It checks in, handles task and result traffic, and remains in its selected loop.
- **Relationship:** the source shows the loader fetching and running a stage. It does not establish that the loader is a long-lived supervisor of a separate stageless process, nor that the stage it receives must be the stageless build in this repository.

These are descriptions of the current Go sources, not claims about every platform or every build configuration.

## Loader: follow the calls

The startup path is:

```text
loader/main.go
  ├─ Custom()
  └─ routine.MainInit()
       ├─ actions.MainPreparations()
       └─ choose channel
            ├─ http  → HTTPMain()
            └─ custom → CustomMain()
```

`Custom()` and `MainPreparations()` currently do nothing. `CustomMain()` also does nothing. The macOS loader's `MainInit` has no TCP or HTTPS case; it recognizes only `http` and `custom` (`implants/mac/loader/main.go`, `routine/start.go`, `custom.go`, `routine/custom.go`, `utils/actions/prep.go`).

The current HTTP path is:

1. `HTTPMain` calls `network.HTTPGetRaw()`.
2. `HTTPGetRaw` sends a GET to the generated `global.Url`, with a 60-second client timeout. It returns status and body in a small response struct (`routine/http.go`, `utils/network/http_core.go`).
3. The routine proceeds only when the request succeeded, the status is 200, and the body is non-empty.
4. `payloadFromResponse` tries `crypt.TryCryptDecrypt`. If that produces an empty string while the original response was non-empty, it uses the original response text instead. This is a fallback in the code; the source does not explain the intended reason for it.
5. The bytes are passed to `stage.RunSharedLibrary`, which calls `macapi.RunStageApp` and discards its boolean result.
6. `HTTPMain` returns after this attempt. `main` then has no more work to do, so absent other process behavior the loader's Go entry point ends.

If the response is unsuccessful, has a non-200 status, or has an empty body, the routine calls `capabilities.Sleep_now()` and tries again. There is no retry limit or cancellation path in this loop. This means the loader's sleep is **between failed or unusable fetch attempts**; the checked-in HTTP routine does not use it as an ongoing post-success check-in cadence.

### What “run the stage” means in this code

`RunStageApp` checks whether the payload begins with a ZIP signature. For a ZIP payload it extracts to a temporary directory, looks for an `.app` bundle, finds an executable in `Contents/MacOS`, and runs that executable. Otherwise it writes the payload to a temporary file and runs that file. Both paths use `exec.Command(...).Run()`, which waits for the child command to finish before returning. Temporary paths are removed with deferred cleanup (`implants/mac/loader/utils/macapi/handlers.go`).

So the checked-in macOS implementation does perform a stage handoff by starting a child process. It does **not** show in-memory injection, a resident watchdog, automatic child restart, or a loader loop that continues after the child exits. The stage runner returns success/failure, but the thin `RunSharedLibrary` wrapper ignores that value, and `HTTPMain` returns either way.

## Loader sleep: exact units and call site

`loader/capabilities/sleep.go` implements `Sleep_now(seconds ...int)`:

- With an explicit argument, it interprets that argument as seconds and multiplies by 1,000.
- With no argument, it starts with a 5,000 ms default. If `global.BeaconDelay > 0`, it uses that value directly as milliseconds.
- It delegates to `macapi.SleepMs`, whose implementation calls Go's `time.Sleep` (`loader/utils/macapi/handlers.go`).

In the loader tree, the only current call to `Sleep_now()` is in the retry branch of `routine.HTTPMain`; it passes no argument. There is no startup sleep call in the shown entry path. Therefore labels such as “sandbox evasion sleep” or “days/weeks lifetime” are not conclusions supported by these call sites.

The Go build preparation code reads the configured `sleep` value as seconds and substitutes `sleep * 1000` for the loader's `BeaconDelay` placeholder; for non-loader Go builds it substitutes seconds as-is (`server/core/logic/implants/steps/compilation/go/utils/prep.py`). This explains the unit conversion visible in the loader source. It does not by itself show that a running loader receives live timing updates from the server: the inspected loader does not have a check-in loop that downloads a new delay.

## Stageless: separate runtime and task loop

The stageless startup path is:

```text
stageless/main.go → StartW()
  ├─ Custom()
  └─ routine.MainInit()
       ├─ install capabilities.Run as task dispatcher
       ├─ actions.MainPreparations()
       └─ choose channel
            ├─ http / https → HTTPMain()
            ├─ tcp           → TCPMain()
            └─ custom        → CustomMain()
```

Here too, generated `Custom`, `MainPreparations`, and `CustomMain` are currently no-ops. Unlike the loader, stageless explicitly selects HTTP, HTTPS, or TCP (`implants/mac/stageless/main.go`, `routine/start.go`).

At a high level, the HTTP routine sends a fingerprint, waits for successful initial server communication, and then loops over pending output, a sleep, a server request, and task dispatch when a response contains work. The TCP routine has its own corresponding connection and retry path. Task execution is dispatched through `capabilities.Run`; task/thread bookkeeping lives in `stageless/utils/tasks` and is in-memory. See `routine/http.go`, `routine/tcp.go`, `utils/actions/fingerprint.go`, and `utils/tasks/` for the actual details.

Stageless `Sleep_now` also has different units from the loader helper: its global `BeaconDelay` is seconds, and an explicit argument is also treated as seconds before conversion to milliseconds (`stageless/capabilities/sleep.go`). The Go preparation code inserts the configured delay in seconds for non-loader builds. Its no-argument call sites include the stageless communication loops. That makes the configured delay part of the polling/retry behavior in those loops, not evidence of a separate startup evasion delay.

## Side-by-side facts

| Question | Loader | Stageless |
| --- | --- | --- |
| What does its current entry path select? | HTTP or no-op custom path | HTTP/HTTPS, TCP, or no-op custom path |
| What does HTTP do? | GET generated URL; retry until a non-empty 200 response, then try to run the response as a stage | Fingerprint/check-in and task/result exchange loop |
| What does no-argument `Sleep_now()` use? | Milliseconds; generated loader delay is seconds converted to milliseconds | Seconds; converted to milliseconds by the helper |
| What happens after successful loader stage invocation? | Stage runner returns; HTTP routine returns | Not applicable: stageless owns its own selected loop |
| Does the source prove loader supervises stageless? | No | No |

Avoid over-reading the table: it compares the current macOS Go files, not intended product behavior across all operating systems.

## What the source does not tell us

The code examined here does not establish:

- why the project has separate loader and stageless builds;
- whether the stage fetched by this loader is always a stageless binary;
- a target lifetime such as seconds, days, or weeks;
- whether “quiet,” “loud,” or a particular signature budget is a project requirement;
- that loader and stageless communicate as peers after startup;
- the operator's intended reason for the raw-response fallback;
- why HTTPS certificate verification is disabled in the inspected HTTP clients.

Those may be answerable from design discussions, build UI, tests, or other platform implementations, but they should not be stated as facts about these Go files without that evidence.

## Source-led study questions

Use these to drive the next reading pass:

1. **Where does the generated URL come from?** Trace the Go compilation step that fills `<url>`, then compare it with `global.Url` and `HTTPGetRaw`.
2. **What does the build actually produce?** Follow the selected `implant_base` and target settings in the Go compilation workflow. Do not infer the returned stage type from the word “loader.”
3. **What does a failed stage run look like to the caller?** Follow `RunStageApp`'s return value through `RunSharedLibrary` and `HTTPMain`; note that the wrapper discards the result.
4. **When is each sleep reached?** Search call sites and read their enclosing loops. A helper's default does not tell you why a particular caller sleeps.
5. **What would distinguish intended design from current behavior?** Look for tests, build configurations, issue/design notes, and the server/UI settings. Keep those sources separate from direct code observations.

## Maintenance observations

These are code-level observations, not claims about the author's intent:

- The loader HTTP retry loop has no maximum attempt count or stop condition.
- The loader and stageless use different delay units internally; the build preparation code compensates when substituting the loader value.
- The loader HTTP client sets `InsecureSkipVerify: true` for HTTPS, so standard certificate verification is disabled in that code path.
- The raw-response fallback can make decryption failure indistinguishable from accepting plain response text unless another layer reports it.
- `RunSharedLibrary` discards the stage runner's boolean result, so that result is not used by `HTTPMain` to decide what happens next.
- Loader `custom` channel selection does not currently do channel work; stageless `CustomMain` is also empty in the checked-in source.

For broader context on the macOS packages and server boundary, see [`architecture.md`](../architecture.md) and [`implants/mac/README.md`](../implants/mac/README.md).
