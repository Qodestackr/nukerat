# Architecture guide: macOS Go components

This guide is an onboarding map to the macOS Go code and its relationship to the NukeRat server. It describes the repository as implemented, with emphasis on code ownership, startup flow, and reliability concerns. The project identifies itself as a post-exploitation/red-team framework; use it only in systems and exercises you are authorized to administer.

## System map

```text
 macOS Go programs                         Server
 ┌─────────────────────┐                 ┌─────────────────────────┐
 │ implants/mac/loader │ ── stage fetch ─▶│ file/HTTP infrastructure│
 └─────────────────────┘                 └─────────────────────────┘
                                                  │
                                                  ▼
 ┌──────────────────────┐  check-in / results  ┌──────────────────────┐
 │ implants/mac/stageless│ ◀──────────────────▶ │ infra HTTP listener  │
 └──────────────────────┘                       └──────────┬───────────┘
                                                          │
                                                          ▼
                                                ┌──────────────────────┐
                                                │ server/core logic    │
                                                │ sessions, tasks, API │
                                                └──────────────────────┘
```

This is a conceptual map, not a deployment diagram: the exact listener and generated implant configuration determine the actual route and transport. `client/` is the operator-facing UI and is outside this guide's Go/macOS focus.

## Where to start reading

| Area | Role | Useful entry points |
| --- | --- | --- |
| `implants/mac/loader` | Small bootstrap program; obtains a stage and attempts to start it | `main.go`, `routine/start.go`, `routine/http.go` |
| `implants/mac/stageless` | Full macOS agent runtime and its capability/task packages | `main.go`, `routine/start.go`, `routine/http.go`, `routine/tcp.go` |
| `server/infra/listeners/http` | HTTP listener and check-in/result handling | `README.md`, then `routes/` and `logic/` |
| `server/core` | Shared server-side application and session logic | `README.md`, then `routes/`, `logic/`, and `schemas/` |
| `server/infra/listeners/file_server` | File-serving infrastructure used by server workflows | `README.md`, `routes/`, and `utils/` |

The loader and stageless directories are separate Go modules (`loader` and `stageless`, both Go 1.21). Their similar package names do not mean they share runtime state; changes to shared-looking code may need to be applied and reviewed in both trees.

## Runtime flows

### Loader

`loader/main.go` runs generated/custom initialization and then `routine.MainInit`. The routine prepares the process and selects a channel. The current macOS loader routes `http` to `HTTPMain` and `custom` to `CustomMain`; it has no TCP case. `HTTPMain` repeatedly requests the configured URL until it gets a non-empty successful response, tries the configured decryption path (and falls back to the response text if that yields no content), then passes bytes to `stage.RunSharedLibrary`. The stage helper delegates to `utils/macapi.RunStageApp`.

The loader is therefore a bootstrap path, not the place to look for the full task loop. Its `custom` routine is currently a no-op. Verify generated configuration and platform-specific stage behavior before assuming a loader feature exists because a similarly named package is present on another operating system.

### Stageless runtime

`stageless/main.go` exports `StartW`, which calls generated/custom initialization and `routine.MainInit`. Startup installs `capabilities.Run` as the task dispatcher, performs preparation, then selects `http`, `https`, `tcp`, or `custom`. `custom` is currently a no-op in `routine/custom.go`.

The HTTP and TCP routines follow the same broad lifecycle: establish or refresh the host/session identity, exchange pending results, wait for server work, dispatch returned work through `utils/tasks`, then collect and return resulting output. HTTP response handling has a configured buffer-size guard in `utils/network/http_core.go`. The task package maintains in-memory task records and thread records; this state is process-local rather than durable.

### Server side

The HTTP listener README describes `manage.py` as the listener startup point and divides the implementation into route entry points, input/output/new-session logic, schemas, and helpers. The listener is the transport-facing part; `server/core` contains broader application logic and API/session-related behavior. When tracing an end-to-end behavior, follow the route into its logic package, then identify calls into core rather than treating a route handler as the whole feature.

## Configuration and shared state

The `utils/global.go` files hold build-time values such as channel, host/URL, path, host tag, timing values, and encryption keys. Many are template placeholders (for example `<host>` and `<aesKey>`) populated by the build/configuration pipeline. `utils/obf` wraps many string literals. Those details are useful when locating configuration flow, but obfuscation is not a substitute for sound transport security or secret management.

Configuration is duplicated between loader and stageless and often has different fields. Trace the generator/build path before changing a field; do not assume a value used by one module is available in the other.

## Stability and maintenance notes

- **Retry behavior:** loader HTTP retries until it receives a usable response. Stageless check-in and output paths also retry in loops. A server outage or unreachable endpoint can therefore keep a process active indefinitely. Consider this when diagnosing resource use or planned maintenance.
- **TLS verification:** the inspected Go HTTP transports set `InsecureSkipVerify: true` for HTTPS. This disables normal certificate verification and leaves transport identity unverified. Treat this as a material security and reliability issue for any legitimate deployment; validate the server certificate before relying on HTTPS.
- **Loader response fallback:** the loader accepts the raw response text when decryption yields no bytes. That can obscure whether the payload was actually encrypted or malformed; errors should be observable during authorized development and staging.
- **TCP behavior:** the stageless runtime includes TCP selection and retry logic; the macOS loader currently does not select TCP. Keep these paths distinct when debugging a configuration mismatch.
- **Task lifecycle:** task and thread registries are in-memory, synchronized maps/slices. Restarting the process clears them. Review lock ownership and task cleanup when changing concurrent task behavior.
- **Custom channel:** macOS `CustomMain` functions currently contain no implementation. A configuration value alone does not provide a working channel.
- **Bounds and response sizes:** the stageless HTTP network code checks response sizes against the task buffer limit. Preserve equivalent bounds when adding parsing or buffering paths, especially for untrusted server responses.
- **Generated values:** runtime globals are templates and may not represent a runnable local configuration. For debugging, establish which build step writes them and avoid committing real endpoint credentials or keys.

## Suggested debugging path

For a startup or connectivity issue, first identify which module is running (`loader` or `stageless`), then follow `main.go` → `routine.MainInit` → selected routine → `utils/network`. For a missing or stale task/result, follow the stageless routine into `utils/tasks`, then trace the matching server listener route and its input/output logic. Use logs and controlled test environments to distinguish network failure, rejected session identity, invalid payload, and dispatch failure; the retry loops can otherwise make these look alike.

## Scope and caveats

This document covers the macOS Go trees and the high-level server boundary. It is not a full protocol specification, command reference, deployment guide, or guarantee that every capability present in the tree is supported on every macOS version. Confirm behavior against the exact build and review platform-specific code before making operational changes.
