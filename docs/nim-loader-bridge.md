# Nim loader bridge: reading the source behind the Go comments

This guide explains the Nim loader code that is present in this repository and compares it with the macOS Go loader. It focuses on the code named by comments such as `nim loader`, `http.nim`, and `runSharedLibrary`.

## First, scope: which Nim code?

There is no Nim source tree under `implants/mac/`. The macOS loader is Go. The matching Nim loader files in this repository are under `implants/linux/loader/`, for example:

- `main.nim`
- `routine/start.nim`
- `routine/http.nim`
- `capabilities/sleep.nim`
- `utils/stage.nim`
- `utils/linapi/handlers.nim`

That matters because the Go comments identify a historical or analogous Nim implementation, but they do not prove that macOS Nim code existed with exactly the same behavior. The Linux Nim source is strong evidence for the named behavior on Linux; the macOS Go code is the evidence for macOS behavior.

## Nim reading guide for these files

You can map the Nim syntax to familiar Go/C ideas like this:

| Nim syntax | Practical reading |
| --- | --- |
| `proc name*(...)` | Define a procedure and export it for other Nim modules. The `*` is visibility, not pointer syntax. |
| `let x = ...` | Immutable local binding, similar to a Go variable that is never reassigned. |
| `var x = ...` | Mutable binding. |
| `import a/b` | Import another Nim module/file. Names from imports are used through module aliases or directly depending on the import. |
| `seq[byte]` | Dynamically sized byte sequence, roughly a byte slice. |
| `openArray[byte]` | Read-only parameter view over an array-like byte collection; often used to accept a sequence without copying it. |
| `discard expression` | Evaluate and intentionally ignore a return value. Similar to assigning a Go return to `_`. |
| `defer: ...` | Schedule cleanup when the current procedure exits, similar to Go `defer`. |
| `addr x` | Address of a value; pointer-oriented code, similar to `&x` in Go. |
| `unsafeAddr x` | Obtain an address even when Nim's usual mutability checks would not allow it. Treat the pointer use as something that needs careful lifetime reasoning. |
| `cast[T](x)` | Explicit type reinterpretation. In the stage handler this crosses from a dynamic symbol pointer to a callable function type. |
| `{.importc, header: "...".}` | Declare a function implemented outside Nim and bind it to a C symbol/header. This is Nim's C interop boundary. |
| `{.cdecl.}` | Use the C calling convention for a function type or procedure. |
| `cint`, `csize_t`, `culong`, `pointer`, `nil` | C-compatible integer/pointer types and a null pointer value. These appear where Nim crosses into OS APIs. |
| `try: ... except CatchableError:` | Catch a recoverable Nim exception. |
| `if condition: value else: other` | Expression form of an if/else; it returns one of the values. |

Names ending in `*` are exported; names without it are module-private by default. The language syntax is compact, but the underlying operations are ordinary control flow, memory, OS, and library calls.

## Nim Linux loader startup

The Nim entry path in `implants/linux/loader` is:

```text
main.nim
  ├─ custom.preface()
  └─ start.main_init()
       ├─ main_preparations()
       └─ select channel
            ├─ http   → httpRoutine.main()
            └─ custom → customRoutine.main()
```

In the checked-in files, `custom.preface()` and `main_preparations()` are no-ops. The startup routine selects `http` or `custom`; it has no TCP branch. The custom routine is also a no-op. These statements come directly from `main.nim`, `routine/start.nim`, `custom.nim`, `routine/custom.nim`, and `utils/actions/prep.nim`.

The structure is very similar to the macOS Go loader's `main → MainInit → channel switch`. That is likely why the Go files carry migration comments. The matching structure does not mean every implementation detail remained the same.

## Nim HTTP fetch-and-stage flow

`implants/linux/loader/routine/http.nim` does the following:

1. Repeatedly calls `http_core.httpGetRaw()`.
2. Accepts a response only when its `ok` flag is true, the status is 200, and the body is non-empty.
3. Calls `payloadFromResponse`: it tries `tryCryptDecrypt(aesKey, raw)` and uses the raw response when decryption returns an empty string for non-empty input.
4. Converts the resulting string into `seq[byte]` using `toBytes` and `copyMem`.
5. Calls `runSharedLibrary(payload)`.
6. Returns from the routine after that call.
7. If the response is unusable, calls `sleep_now()` and repeats.

The fetch helper uses Nim's HTTP client, sends a GET to the generated `url`, and returns an empty/default response if a `CatchableError` is raised. The HTTPS branch configures `CVerifyNone`, so certificate verification is disabled in this code path. Unlike the Go loader HTTP client, this Nim helper does not set an explicit 60-second client timeout in the shown source (`utils/network/http_core.nim`).

## What Nim `runSharedLibrary` means on Linux

The name `runSharedLibrary` has an important platform-specific meaning in the Linux Nim implementation. `utils/stage.nim` forwards the payload to `linapi/handlers.nim`, where `loadSharedLibrary` uses Linux dynamic-loading interfaces to load the payload as a shared library in the current process and look up the exported symbol `StartW`. If the symbol is found, the code calls it as a no-argument C-convention function. The helper returns a boolean, but `runSharedLibrary` discards it.

This is an **in-process shared-library stage path**. It is not what the macOS Go implementation currently does. This document names the mechanism so you can interpret the source; it is not a recipe for building or running a stage.

There is another control-flow detail: after the library entry function returns, the Nim HTTP routine returns too. The visible source does not show the loader restarting that entry function or continuing its HTTP retry loop after the stage call.

## Nim sleep semantics

The Nim loader helper is:

```nim
proc sleep_now*(seconds = -1) =
  let sec = if seconds >= 0: seconds else: (if beaconDelay <= 0: 5 else: beaconDelay)
  sleepMs(culong(sec * 1000))
```

Read it in steps:

1. The argument defaults to `-1`, which is a sentinel meaning “use the configured delay.”
2. If a caller passes zero or a positive value, that value is treated as seconds.
3. Otherwise, the helper uses `beaconDelay`; if that is non-positive, it uses 5 seconds.
4. It converts seconds to milliseconds and calls `sleepMs`.

The Nim Linux loader HTTP routine calls `sleep_now()` with no argument only after an unusable fetch response. So in that source it is a retry wait, not a separately visible startup delay.

The Linux Nim `sleepMs` implementation uses POSIX `nanosleep`. It supplies one requested interval and ignores the returned remaining interval. The macOS Go helper uses Go's `time.Sleep` instead. Those are different implementation choices even though both expose a millisecond sleep helper.

## Direct comparison: Nim Linux loader vs macOS Go loader

| Behavior | Linux Nim loader | macOS Go loader |
| --- | --- | --- |
| Startup shape | `main` → `main_init` → HTTP/custom selection | `main` → `MainInit` → HTTP/custom selection |
| Current custom path | No-op | No-op |
| Current HTTP path | GET, retry on unusable response, then stage call and return | GET, retry on unusable response, then stage call and return |
| Stage interpretation | Loads a shared library into the current process and calls `StartW` | Treats ZIP as an app bundle or otherwise as an executable, then starts a child process |
| Does the stage call return a result to the routine? | `loadSharedLibrary` returns bool, but wrapper discards it | `RunStageApp` returns bool, but wrapper discards it |
| Sleep API | Optional integer argument with `-1` sentinel; seconds | Variadic integer; no argument uses global milliseconds, explicit argument is converted from seconds |
| HTTP client behavior visible here | Catches HTTP exceptions as an empty response; no explicit timeout shown; HTTPS verification disabled | 60-second timeout; HTTPS verification disabled |

The high-level routine shape is similar. The stage execution mechanism and some helper semantics differ. Do not transfer the Linux Nim stage behavior to macOS just because the Go comments mention Nim.

## Why do the Go comments say Nim?

The comments in macOS Go call out correspondences such as `main_init`, `http.nim`, `sleep_now`, and `runSharedLibrary`. The Linux Nim tree contains matching names and broadly matching routine structure. This supports reading those comments as migration/analogy notes.

The comments alone do **not** answer why the macOS port changed the stage mechanism, whether the Linux implementation was a direct source for it, or whether the Go implementation is intended to preserve all Nim behavior. No macOS Nim files are present here to settle those questions. For exact behavior, follow the Go implementation at the macOS path.

## Source map for a careful comparison

- Linux Nim entry and dispatch: [`implants/linux/loader/main.nim`](../implants/linux/loader/main.nim), [`routine/start.nim`](../implants/linux/loader/routine/start.nim)
- Linux Nim HTTP and sleep: [`routine/http.nim`](../implants/linux/loader/routine/http.nim), [`capabilities/sleep.nim`](../implants/linux/loader/capabilities/sleep.nim)
- Linux Nim HTTP helper and stage handler: [`utils/network/http_core.nim`](../implants/linux/loader/utils/network/http_core.nim), [`utils/stage.nim`](../implants/linux/loader/utils/stage.nim), [`utils/linapi/handlers.nim`](../implants/linux/loader/utils/linapi/handlers.nim)
- macOS Go equivalents: [`implants/mac/loader/main.go`](../implants/mac/loader/main.go), [`routine/start.go`](../implants/mac/loader/routine/start.go), [`routine/http.go`](../implants/mac/loader/routine/http.go), [`capabilities/sleep.go`](../implants/mac/loader/capabilities/sleep.go), [`utils/stage/stage.go`](../implants/mac/loader/utils/stage/stage.go), [`utils/macapi/handlers.go`](../implants/mac/loader/utils/macapi/handlers.go)
- Broader macOS comparison: [`loader-vs-stageless.md`](loader-vs-stageless.md)
