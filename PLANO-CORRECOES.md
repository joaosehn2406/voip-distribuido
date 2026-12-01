# Remediation plan: voip-distribuido

Static review of the whole repository (Central, audio-relay, Ramal, Auditoria, Terraform, demo scripts).
Nothing was executed: every finding comes from reading the code, so each has a **confidence** (High = visible in the code path; Medium = depends on runtime behaviour that should be confirmed with a repro).

## Risk scale (0–10, 10 = highest risk)

| Score | Meaning |
|---|---|
| 9–10 | Anyone who can reach the system can take over calls/data, or the system loses data silently |
| 7–8 | Serious: stuck state that needs manual repair, missing authentication on a control plane, single point of failure |
| 5–6 | Moderate: wrong results in realistic failure sequences, resource exhaustion, weakened isolation |
| 3–4 | Low: hygiene, scalability limits, missing operational safety nets |
| 0–2 | Cosmetic / nice to have |

Scores assume the system is exposed beyond a single-laptop MiniStack demo (real AWS or a shared LAN). For the pure local demo, subtract about 2 from the security items.

---

## Findings

### Score 9

| ID | Where | Issue | Fix |
|---|---|---|---|
| **S1** | `CentralVoip/src/Central.Api/Sip/SipProxy.cs:154-178` (REGISTER), `:203` (INVITE check) | **SIP has no authentication.** Any host can `REGISTER` as any extension (e.g. 1002) and receive that user's calls; the registration also inserts the number into the `extensions` table. The INVITE identity check compares only the IP address, not the port or any credential, and UDP source addresses can be spoofed. *(High)* | Digest authentication (401/407 challenge, nonce store with expiry) with a per-extension secret kept by the Ramal service. Compare the full endpoint (IP:port) for in-dialog requests. Only create extensions through the Ramal registry, never from REGISTER. |

### Score 8

| ID | Where | Issue | Fix |
|---|---|---|---|
| **S2** | Central `Program.cs:122-154` (`/extensions`, `/calls`, `/calls/{id}/answer\|reject\|hangup`); Ramal `ExtensionController.upsert`, `SessionController.release`; media node `ControlApi` PUT/DELETE `/sessions` | **Control planes are unauthenticated.** Anyone inside the VPC/LAN can answer or hang up any call, block any extension, fill every media-node slot, or delete a live audio session. *(High)* | Service-to-service auth (shared HMAC/JWT or mTLS between Central ↔ Ramal ↔ media nodes). Remove `answer/reject/hangup` from the public API or restrict them to the SIP path. Keep the security-group rules as a second layer, not the only one. |
| **B1** | `Domain/CallService.cs:224-240` (`SweepAsync`), `Sip/SipProxy.cs:570-583` | **Calls in `in_call` never time out.** The sweep only handles `ringing` and `connecting`. If the BYE is lost, a softphone crashes, or `central-sip` restarts (dialogs are in memory), the call stays `in_call` forever: both extensions stay `busy`, the Ramal session stays `open` (so later calls get 409), the media slot is held until idle-reap, and **no `call.completed` event is ever published** (Auditoria loses the call). *(High)* | Add an `in_call` watchdog: heartbeat/`updated_at` refreshed from SIP (session timers RFC 4028 or periodic OPTIONS) and a sweep that completes calls with no signalling for N minutes as `answered` with the last known time. Persist active dialogs (or at least the Call-ID → call_id map) so a restart can resume or close them. |

### Score 7

| ID | Where | Issue | Fix |
|---|---|---|---|
| **A1** | `SipHostedService` + Terraform `central-sip` (`single_instance = true`) | **`central-sip` is a single point of failure with all state in memory** (`_regs`, `_dialogs`, `_fwds`, `_txns`). A restart drops every registration (callees return 404 until their next REGISTER, which can be up to the client-chosen `Expires`, default 3600 s because `ParseExpires` does not cap it) and every active dialog (BYE → 481). *(High)* | Cap `Expires` (e.g. 60–300 s, reply with the clamped value). Move registrations to Postgres/Redis. Plan an active/standby or sticky-NLB design for more than one SIP instance. |
| **M1** | `audio-relay/src/AudioRelay/UdpBridge.cs:246-264` | **RTP latching can be hijacked.** Each leg locks to the first packet's source address. Ports are predictable (`PortMin + slot*4`), so an attacker who sends one packet to leg B before the callee does receives the other party's audio; after `Relatch` (5 s) of silence (hold, VAD) any sender can take over. Media is plain RTP, no SRTP. *(High)* | Latch only from the address announced in the SDP (`c=`/`m=`) and require it to match the first packet's IP; extend relatch window only for the same IP; plan SRTP (SDES/DTLS-SRTP). |

### Score 6

| ID | Where | Issue | Fix |
|---|---|---|---|
| **B2** | `SipProxy.cs:248-254` and `:263-268` | **A failed or cancelled setup leaves the DB call alive.** When the caller CANCELs, or the 10 s setup deadline passes, while the call is still `requested`/`connecting`, the proxy answers 487/503 but never fails or hangs up the call in the database. The worker later moves it to `ringing`, no INVITE is ever sent, and 30 s later the sweep completes it as `missed`: both extensions are `busy` for 30–45 s, and Auditoria records a call nobody made. *(High)* | On cancel/deadline call `FailAsync(callId, "caller_cancelled"/"setup_timeout", [requested, connecting, ringing])` (add `requested` to the allowed states) so reservations are compensated immediately. |
| **B3** | `SipProxy.cs:440, 404, 544-568` | **Answer/hangup persistence race.** `AnsweredAsync` and `HangupAsync` run in separate `Task.Run` loops with independent backoff. If the DB flaps, the BYE can be persisted first: `HangupAsync` from `ringing` records outcome `missed` and the late `AnsweredAsync` returns Conflict, so an answered call is stored as missed with duration 0. *(Medium: needs a DB outage between 200 OK and BYE)* | Serialise per call: one ordered work queue per `callId` (or a single `PersistInBackground` chain that runs answer → hangup in order). |
| **O1** | `Workers/OutboxPublisher.cs` (`PublishBatchAsync`) | **Head-of-line blocking and no dead-letter.** Rows are read `ORDER BY created_at`; one event that SNS permanently rejects blocks everything behind it forever. `attempts` is incremented only on success (the failure rolls back the transaction), so it is always 1 and useless. Publishing happens while the DB transaction (and row locks) is open. *(High)* | Record failures outside the transaction (`attempts`, `last_error`, `next_attempt_at`), skip rows past N attempts into a dead-letter state, publish in SNS batches, alert on the oldest unpublished row age. |
| **D1** | `Auditoria app/services/call_repository.rb` `list`, `calls_controller.rb#index` | **Every list request is a full DynamoDB Scan + in-memory sort/paginate.** Cost and latency grow linearly with history; one client looping the endpoint can burn read capacity. The endpoint is also unauthenticated and exposes call metadata (numbers, times). *(High)* | Add GSIs (`caller+started_at`, `callee+started_at`, `status+started_at`) and use `Query` with `Limit`/`ExclusiveStartKey` pagination; add authentication. |
| **I1** | `infra-terraform/iam.tf` (`aws_iam_role.execution`) | **One shared ECS execution role can read every DB secret, including the RDS master.** It breaks the per-service database isolation described in `database.tf`: a compromised task definition/image pull path exposes all credentials. *(High)* | One execution role per service, each limited to its own secret ARNs; only `db-init` gets the master secret, via its own role. |
| **R1** | `SipProxy.cs:70-73, 410-421, 570-583`; media node `SessionManager._released` | **Unbounded memory and trivial DoS.** `_regs` entries are never pruned; every UDP packet starts a new `Task`; `_txns` is keyed by attacker-controlled Call-ID/CSeq/branch; `_fwds` lives 2 h; `OnResponseAsync` does not check that a response comes from the callee (`from == fwd.Target`) so a forged 486/200 can end a call if the branch is guessed. The media node's `_released` tombstone dictionary grows with any unauthenticated `DELETE /sessions/{id}`, and a pre-planted tombstone makes a later legitimate PUT fail with 410. Ramal stores a `released` row per arbitrary callId the same way. *(High)* | Prune expired registrations in `CleanupLoopAsync`; bounded channel + worker pool instead of `Task.Run` per packet; per-source rate limit; validate response source; cap tombstone count (and require auth, see S2). |
| **X1** | `CentralVoip/.../Schema.cs`, `ramal-service/.../V2__seed_ramais.sql`, `MapFailure` | **Central and Ramal disagree about which extensions exist.** Central creates a row for any number that REGISTERs; Ramal only seeds 1001–1040 and 2001–2040 (and limits numbers to 20 chars). A call to an unseeded or long number fails in the Ramal step (404/500) and the caller sees a generic 503 instead of 404/403. *(High)* | Make Ramal the single source of truth for extensions; Central validates number format/length at the edge and maps Ramal's `extension_not_found`/`extension_blocked` to SIP 404/403. |

### Score 5

| ID | Where | Issue | Fix |
|---|---|---|---|
| **C1** | `CentralOptions.cs:8`, `ramal-service/.../application.yml:10-12`, compose files | **Silent fallback to default credentials** (`central/central`, `ramal/ramal`) if an env var is missing; the standalone compose files publish Postgres with those passwords on all interfaces. *(High)* | Fail fast in non-development when `DATABASE_CONNECTION_STRING`/`DB_PASSWORD` is unset; bind dev ports to `127.0.0.1`. |
| **N1** | `CentralVoip/src/Central.Api/Dockerfile`, `auditoria-voip/Dockerfile` | Containers run as **root**; Auditoria ships `build-essential` and dev/test gems in the runtime image. *(High)* | Multi-stage build, `USER $APP_UID` (Central), non-root user and `BUNDLE_WITHOUT=development:test` (Auditoria). |
| **T1** | repo-wide (after the cleanup you requested) | **There is no automated test or CI left.** The only CI workflow lived in the duplicate `voip-distribuido-final-v4/` copy that was deleted, so it never ran on this repository anyway. Several docs still advertise test counts. *(High)* | Decide: restore the tests from git (`git restore --staged --worktree`) or accept no tests. Either way add a minimal CI (build + `terraform validate` + compose lint). |

### Score 4

| ID | Where | Issue | Fix |
|---|---|---|---|
| **L1** | `CallService.ClaimAndReserveAsync`, `SweepAsync` | `requested` calls never expire. After a worker outage they are processed minutes later, reserving extensions for calls whose caller already received 503. | Expire `requested` older than the setup timeout (`failed: setup_timeout`). |
| **L2** | `audio-relay` `ReapIdle` (90 s) | A call on hold with no RTP *and* no RTCP is reaped by the node while the DB still says `in_call`; audio never returns. | Tie reaping to call state (Central DELETE) with a much longer idle limit, or send keep-alive. |
| **L3** | `CallService.CompleteAsync` → `ReleaseNowAsync` | Releases run inline after commit; in the sweep up to 20 calls × 2 releases × 5 s can stall worker 0's loop. | Fire releases from the pending-release queue only. |
| **L4** | `MediaNodeAudioRelay`, `DynamoMediaNodeDirectory` | `control_url`/`host` come straight from the `media-nodes` table and are persisted and used as HTTP targets and SDP addresses; anyone able to write that table redirects Central traffic and media (SSRF-like). | Allow-list node URLs (VPC CIDR / Cloud Map names), restrict `PutItem` on `media-nodes` to the node roles. |
| **E1** | all services | **No unbounded-growth control:** `outbox` (published rows), `pending_releases`, Ramal `processed_events`/`call_sessions`, `pending` tombstones are never pruned. | Retention jobs (e.g. delete published outbox rows > 7 d; partition or TTL elsewhere). |
| **E2** | Terraform / SQS / SNS | No CloudWatch alarms on DLQ depth, oldest outbox row, or consumer lag; `/health` only checks the DB. Poison messages sit in DLQs unnoticed. | Alarms + a `/ready` that also checks the broker and workers' last tick. |
| **E3** | `infra-terraform` | Local `terraform.tfstate` holds all generated passwords; `apply -auto-approve` in `tf.sh`; `docker.sock` mounted into MiniStack (root-equivalent on the host). Fine for a demo, not for AWS. | Remote backend with encryption and locking before any real-AWS use; keep `-auto-approve` demo-only. |
| **E4** | `Schema.cs` | Schema is evolved by ad-hoc `ALTER TABLE … IF NOT EXISTS` run by every replica at startup (Ramal already uses Flyway). | Move Central to versioned migrations (Flyway/DbUp). |
| **E5** | repo layout | Three copies of Central/Auditoria code: the live tree, `central-patch/*.patch`/`auditoria-patch/*.patch` (~3,500 lines), and `central-patch/src/**` which already **differs** from `CentralVoip/src/**` (Program.cs, CentralOptions.cs, RamalHttpClient.cs). `CLAUDE.md` demands that "original zip + patches == folder", which cannot be checked here (the zip is not in the repo). | Pick one source of truth (the tree), delete `central-patch/src`, keep patches only as history or drop them. |

### Score 3

| ID | Where | Issue | Fix |
|---|---|---|---|
| **P1** | `SipProxy.SetupAsync:236-244` | Polls Postgres every 100 ms per pending call (up to 10 s) → ~100 queries/s per call attempt. | Exponential poll or `LISTEN/NOTIFY`. |
| **P2** | `SipMessage.TryParse` | Parser accepts only CRLF (bare-LF clients fail), has no header-count/size limit, ignores `Content-Length`; `ParseExpires` uses `int.Parse` (overflow → exception, no reply). | Harden parser, use `TryParse`, cap sizes. |
| **P3** | `Idempotency` | `POST /calls` has no idempotency key; a client retry creates two calls. | `Idempotency-Key` header persisted on `calls`. |
| **P4** | `sqs_consumer.rb` | Auditoria consumer reads one message per receive (`max_number_of_messages: 1`); throughput limited to one round trip per event. | Batch of 10 with per-message deletes. |
| **P5** | Ramal | `GET /sessions?status=all`/`/stats/events` unauthenticated and unpaged beyond a fixed LIMIT. | Auth + pagination. |

### Score 2

| ID | Where | Issue |
|---|---|---|
| **H1** | `CallWorker.ConnectAsync` | `Task.WhenAny(mediaTask, Task.Delay(timeout, ct))` leaves the delay timer running; `ContinueWith(async …)` swallows exceptions from `ReleaseSessionAsync` (the DB pending release still covers it). |
| **H2** | `SipProxy.Dispose` | Does not dispose `_cts`; `ReceiveLoopAsync` `continue`s on `SocketException` without delay (can spin if the socket is permanently broken). |
| **H3** | `launchSettings.json`, `appsettings.json` | `launchBrowser: true` on an API; `AllowedHosts: "*"`. |
| **H4** | `.env.example` and root `README.md` are **empty files**; there is no root `.gitignore` (a future root `.env` would not be ignored). |

---

## Execution plan

Per `CLAUDE.md`, changes to **Central** and **Auditoria** need your approval before being applied (and the `defesa-correcoes` patches regenerated). Ramal, audio-relay, Terraform and `demo/` can be fixed freely.

### Phase 0: finish the cleanup (low effort, no behaviour change)
1. Remove stale references to deleted files: `CLAUDE.md` (quick-validation block, test counts), `SUBIR.md`, `VALIDACAO.md`, `tutorial.md` (`testar-sip.ps1`, `t01`), READMEs (`dotnet test`, `rspec`), `ramal-service/Dockerfile` + `docker-compose.yml` comments ("roda os testes JUnit"), `auditoria-voip/Gemfile` (`rspec-rails`).
2. Fill or delete the empty `README.md` and `.env.example`; add a root `.gitignore`.
3. Resolve E5 (delete `central-patch/src`, decide the fate of the patch directories).

### Phase 1: stop-the-bleeding bugs (B1, B2, B3, O1, L1)
Central-only, needs approval. Order matters: B2 → L1 → B1 → B3 → O1. Each one is a small change in `CallService`/`SipProxy`/`OutboxPublisher`; B1 also needs the `in_call` heartbeat design decision.

### Phase 2: security baseline (S1, S2, M1, R1, I1, C1)
Introduce one shared service-auth mechanism first (S2), then SIP digest auth (S1) backed by the Ramal registry (X1), then relay latch hardening (M1) and the DoS limits (R1). Terraform: per-service execution roles (I1).

### Phase 3: resilience and scale (A1, D1, L2–L4, E1–E4)
SIP registration persistence/clamp, Auditoria GSIs, retention jobs, alarms, remote Terraform backend, Flyway for Central.

### Phase 4: hygiene (N1, T1, P*, H*)
Containers as non-root, CI, parser hardening, idempotency keys, minor cleanups.

## What was *not* reviewed
`demo/*.sh` / `*.ps1` scenario logic beyond skimming, the three `*.patch` files line by line, `variables.tf`/`media.tf`/`network.tf` details, and anything that needs a running stack. Findings marked *(Medium)* should be reproduced before fixing.
