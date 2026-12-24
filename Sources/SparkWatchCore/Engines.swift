import Foundation

// Multi-engine inference adapter.
//
// Every payload shape below was captured from a running server, not guessed:
//
//   vLLM        : vllm:generation_tokens_total / num_requests_running / gpu_cache_usage_perc
//                 (live: spark-a :18300, Qwen3.8-Flash-Next)
//   SGLang      : sglang:generation_tokens_total / num_running_reqs / gen_throughput
//                 (shape from the an x86 two-GPU box SGLang deployment, same family as vLLM)
//   llama.cpp   : llamacpp:tokens_predicted_total / prompt_tokens_total /
//                 requests_processing / requests_deferred / predicted_tokens_seconds,
//                 plus /v1/models `meta` {n_ctx, n_params, ftype}.
//                 `/metrics` only exists with `--metrics`, otherwise HTTP 501.
//                 (live: local llama-server 0.4.1, Qwen2.5-0.5B-Q4_K_M)
//   LM Studio   : /api/v0/models [{id, arch, quantization, state, max_context_length}].
//                 ⚠ `/metrics` answers **HTTP 200 with an error JSON body** —
//                 `{"error":"Unexpected endpoint or method. (GET /metrics)"}`,
//                 so the status code proves nothing; the body must be validated.
//   Ollama      : /api/ps [{name, size, size_vram, expires_at}] — no counters at all.
//   Hyperflare  : flare_* metrics (generated/prefill tokens, cache reuse,
//                 active/pending, KV pool, draft acceptance) + /v1/models for
//                 the model alias, modality and 1M context length.
//   Generic     : /v1/models (OpenAI-compatible) — model name + reachability only.
//
// The UI keys off `capabilities`, so a node backed by an engine without counters
// shows "no rate metrics" instead of an empty speed readout that looks broken.

public enum EngineKind: String, Sendable, CaseIterable {
    case vllm, sglang, llamaCpp = "llama.cpp", tensorFold = "TensorFold", hyperflare = "Hyperflare", tgi
    case ollama = "Ollama", lmStudio = "LM Studio"
    case omlx = "oMLX"
    case openAICompatible = "OpenAI 兼容"

    public var label: String { rawValue }
}

public struct EngineCapabilities: Sendable, Equatable {
    public var hasTokenCounters = false
    public var hasRequestCounters = false
    public var hasSpeed = false
    public var hasModelDetail = false

    public init(
        hasTokenCounters: Bool = false,
        hasRequestCounters: Bool = false,
        hasSpeed: Bool = false,
        hasModelDetail: Bool = false
    ) {
        self.hasTokenCounters = hasTokenCounters
        self.hasRequestCounters = hasRequestCounters
        self.hasSpeed = hasSpeed
        self.hasModelDetail = hasModelDetail
    }
}

/// Where a probe's HTTP actually goes. Two implementations, so the same probe
/// logic serves both paths: straight over the network, or — when macOS blocks an
/// unsigned app from reaching a LAN/tailnet address — through the SSH channel we
/// already own, running `curl` on the box against its own loopback.
public protocol MetricsTransport: Sendable {
    func get(_ url: URL, timeout: TimeInterval) async throws -> (body: Data, status: Int)
}

/// Internal reasons the collector short-circuits a probe. Never surfaced to the
/// person watching: they exist so a known-dead path is not retried every cycle.
public enum InferenceProbeError: Error {
    /// The direct transport is known not to work for this endpoint (a box-local
    /// port, or macOS Local Network permission): go straight to the SSH channel
    /// instead of burning another timeout first.
    case directKnownBlocked
}

public struct DirectTransport: MetricsTransport {
    private let session: URLSession
    private let apiKey: String?

    public init(timeout: TimeInterval = 8, apiKey: String? = nil) {
        self.session = HTTP.noProxySession(timeout: timeout)
        self.apiKey = apiKey
    }

    public func get(_ url: URL, timeout: TimeInterval) async throws -> (body: Data, status: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if let key = apiKey { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (data, status)
    }
}

public struct SshCurlTransport: MetricsTransport {
    public let user: String
    public let host: String
    public let apiKey: String?

    public init(user: String, host: String, apiKey: String? = nil) {
        self.user = user
        self.host = host
        self.apiKey = apiKey
    }

    public func get(_ url: URL, timeout: TimeInterval) async throws -> (body: Data, status: Int) {
        // The URL is only used for its path and port; the request itself runs on
        // the remote box against its own loopback.
        let path = url.path.isEmpty ? "/" : url.path
        let port = url.port ?? 80
        let auth = apiKey.map { "-H 'Authorization: Bearer \($0)' " } ?? ""
        let script = """
        curl -s -m \(Int(timeout)) \(auth)-o /tmp/.sw_probe.$$ -w '%{http_code}' http://127.0.0.1:\(port)\(path); \
        echo; cat /tmp/.sw_probe.$$ 2>/dev/null; rm -f /tmp/.sw_probe.$$
        """
        let output = try await SshRunner.run(user: user, host: host, script: script, timeout: timeout + 6)
        // First line is the status code, the rest is the body.
        guard let newline = output.firstIndex(of: "\n") else { return (Data(), -1) }
        let status = Int(output[..<newline].trimmingCharacters(in: .whitespaces)) ?? -1
        let body = String(output[output.index(after: newline)...])
        return (Data(body.utf8), status)
    }
}

public struct InferenceProbe: Sendable {
    private let transport: any MetricsTransport

    public init(transport: any MetricsTransport = DirectTransport()) {
        self.transport = transport
    }

    /// Probe one endpoint in an engine-agnostic order and return whatever the
    /// engine actually exposes. Never throws for "engine has no metrics" — that
    /// is a normal answer, reported through the sample's capabilities.
    ///
    /// The rate tracker stays with the caller: it is actor-isolated state, and
    /// Swift refuses to pass that as `inout` into an async call.
    public func probe(baseURL rawBase: String) async throws -> InferenceSample {
        guard let base = URL(string: rawBase.trimmingCharacters(in: .whitespaces)),
            base.scheme != nil, base.host != nil
        else {
            throw DashboardError.transport("推理端点 URL 不合法: \(rawBase)")
        }

        // Reachability first, with a short leash. Probing every candidate path on
        // a dead endpoint used to burn ~44 s (five 8-second timeouts) before
        // reporting anything, during which the UI believed nothing was configured.
        guard await reachable(base: base, path: "") else {
            throw DashboardError.transport("端点无响应: \(rawBase)")
        }

        // 1. Prometheus metrics — richest source when it exists.
        if let text = try await fetchMetrics(base: base),
            let snapshot = PrometheusParser.parse(text)
        {
            var sample = sample(from: snapshot, base: base)
            // Prefer the engine's own rate; a counter delta overrides it in the
            // collector when the engine has one.
            sample.decodeTPS = snapshot.nativeGenerationTPS
            sample.capabilities = .init(
                hasTokenCounters: true,
                hasRequestCounters: true,
                hasSpeed: snapshot.nativeGenerationTPS != nil
                    || snapshot.generationTokens > 0
                    || sample.engine == EngineKind.hyperflare.label,
                hasModelDetail: true
            )
            // Hyperflare's /metrics has no model label and its /health is only
            // {"status":"ok"}; /v1/models is where its alias, modality and
            // context window live. Read it once, before the generic name fallback.
            if sample.engine == EngineKind.hyperflare.label,
                let card = try await fetchJSON(base: base, path: "v1/models")
            {
                Self.mergeHyperflareModelCard(card, into: &sample)
            }
            if sample.model == nil {
                sample.model = await modelName(base: base)
            }
            // TensorFold keeps its live state in /health, not in the counters.
            // Merged here so the sample can say "prefilling 4" instead of nothing.
            if sample.engine == EngineKind.tensorFold.label,
                let health = try await fetchJSON(base: base, path: "health")
            {
                Self.mergeTensorFoldHealth(health, into: &sample)
            }
            return sample
        }

        // 1b. TensorFold without keyed /metrics: /health alone names the model and
        // the live counts (this deployment keeps /health open).
        if let health = try await fetchJSON(base: base, path: "health"),
            ((health["status"] as? String) == "ok" && health["max_batch_size"] != nil)
                || (health["ok"] as? Bool) == true
        {
            var sample = InferenceSample()
            sample.engine = EngineKind.tensorFold.label
            sample.endpoint = base.absoluteString
            var model: String? = (health["model"] as? String)
                ?? ((health["model_ids"] as? [String])?.first)
            if model == nil { model = await modelName(base: base) }
            sample.model = model
            Self.mergeTensorFoldHealth(health, into: &sample)
            sample.capabilities = .init(
                hasTokenCounters: health["completion_tokens_total"] != nil,
                hasRequestCounters: health["requests_total"] != nil,
                hasSpeed: true, hasModelDetail: true)
            return sample
        }

        // 2. Ollama.
        if let ollama = try await fetchJSON(base: base, path: "api/ps"),
            let models = ollama["models"] as? [[String: Any]]
        {
            // An installed-but-idle Ollama serves nothing, so it is not this
            // node's engine. Claiming it made a tensor-parallel worker (a Spark
            // that only runs a rank, and happens to have Ollama installed from
            // months ago) show up in the panel as "Ollama · qwen2.5:0.5b".
            // Report an endpoint with no engine instead; the panel then says
            // nothing about an engine rather than something false.
            guard !models.isEmpty else {
                var idle = InferenceSample()
                idle.endpoint = base.absoluteString
                idle.capabilities = .init()
                return idle
            }
            var sample = InferenceSample()
            sample.engine = EngineKind.ollama.label
            sample.endpoint = base.absoluteString
            if let first = models.first {
                sample.model = first["name"] as? String ?? first["model"] as? String
                if let vram = (first["size_vram"] as? NSNumber)?.doubleValue {
                    sample.vramBytes = UInt64(max(vram, 0))
                }
                // `/api/ps` carries the model facts too — quantisation and
                // parameter size, quoted as strings ("494.03M").
                if let details = first["details"] as? [String: Any] {
                    sample.quantization = details["quantization_level"] as? String
                    if let size = details["parameter_size"] as? String {
                        sample.parameterCount = Self.parseParameterSize(size)
                    }
                    sample.architecture = details["family"] as? String
                }
                sample.loadedModels = models.count
            } else {
                sample.loadedModels = 0
            }
            sample.capabilities = .init(hasModelDetail: true)
            return sample
        }

        // 3. LM Studio.
        if let lmstudio = try await fetchJSON(base: base, path: "api/v0/models"),
            let models = lmstudio["data"] as? [[String: Any]]
        {
            var sample = InferenceSample()
            sample.engine = EngineKind.lmStudio.label
            sample.endpoint = base.absoluteString
            let loaded = models.first { ($0["state"] as? String) == "loaded" }
            let chosen = loaded ?? models.first
            sample.model = chosen?["id"] as? String
            sample.quantization = chosen?["quantization"] as? String
            sample.architecture = chosen?["arch"] as? String
            sample.contextLength = (chosen?["max_context_length"] as? NSNumber)?.intValue
            sample.loadedModels = loaded == nil ? 0 : 1
            sample.capabilities = .init(hasModelDetail: true)
            return sample
        }

        // 4. Generic OpenAI-compatible model list (llama.cpp included: its
        //    /v1/models carries a `meta` block with real model facts).
        if let listed = try await fetchJSON(base: base, path: "v1/models") {
            let entries = (listed["data"] as? [[String: Any]]) ?? (listed["models"] as? [[String: Any]])
            guard let first = entries?.first else { throw DashboardError.malformedTelemetry }
            let owner = first["owned_by"] as? String
            // oMLX（Apple Silicon MLX 推理服务）：/v1/models 每项 owned_by == "omlx"
            // （oMLX server.py 里写死）。指标在 /api/status：会话累计计数 + 引擎平均
            // 速率；累计时长从平均速率反推，供 EngineDecodeRateTracker /
            // PrefillRateTracker 在请求结算边界算速率。它没有 Prometheus /metrics。
            if owner == "omlx" {
                var sample = InferenceSample()
                sample.engine = EngineKind.omlx.label
                sample.endpoint = base.absoluteString
                sample.model = first["id"] as? String ?? first["name"] as? String
                sample.capabilities = .init(
                    hasTokenCounters: true,
                    hasRequestCounters: true,
                    hasSpeed: true,
                    hasModelDetail: true
                )
                if let status = try await fetchJSON(base: base, path: "api/status") {
                    Self.mergeOMLXStatus(status, into: &sample)
                }
                return sample
            }
            var sample = InferenceSample()
            sample.engine = owner == "llamacpp" ? EngineKind.llamaCpp.label : EngineKind.openAICompatible.label
            sample.endpoint = base.absoluteString
            sample.model = first["id"] as? String ?? first["name"] as? String
            if let meta = first["meta"] as? [String: Any] {
                sample.contextLength = (meta["n_ctx"] as? NSNumber)?.intValue
                sample.quantization = meta["ftype"] as? String
                sample.parameterCount = (meta["n_params"] as? NSNumber)?.doubleValue
            }
            sample.capabilities = .init(hasModelDetail: true)
            return sample
        }

        // 5. Last resort: is anything alive there at all?
        for path in ["health", "props", ""] {
            if await reachable(base: base, path: path) {
                var sample = InferenceSample()
                sample.engine = EngineKind.openAICompatible.label
                sample.endpoint = base.absoluteString
                sample.capabilities = .init()
                return sample
            }
        }
        throw DashboardError.transport("端点无响应: \(rawBase)")
    }

    // MARK: - Transports

    /// Fetch `/metrics`, treating "HTTP 200 with an error body" as no metrics —
    /// LM Studio does exactly that, so the body is the only trustworthy signal.
    private func fetchMetrics(base: URL) async throws -> String? {
        guard let (data, status) = try? await transport.get(
            base.appending(path: "metrics"), timeout: 8
        ), status == 200
        else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard PrometheusParser.looksLikeMetrics(text) else { return nil }
        return text
    }

    private func fetchJSON(base: URL, path: String) async throws -> [String: Any]? {
        guard let (data, status) = try? await transport.get(base.appending(path: path), timeout: 8),
            status == 200,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    private func reachable(base: URL, path: String) async -> Bool {
        let url = path.isEmpty ? base : base.appending(path: path)
        // 3 s: enough for a local or tailnet box, short enough that a dead
        // endpoint is reported quickly instead of stalling the UI.
        guard let (_, status) = try? await transport.get(url, timeout: 3) else { return false }
        // Any HTTP answer counts as alive, including 404: vLLM answers 404 on `/`
        // while serving fine, and one engine's root path says nothing about
        // whether its own model endpoint exists. Only "no response at all"
        // (status <= 0) means dead.
        return status > 0
    }

    /// The model name when the metrics text has none (llama.cpp keeps it in
    /// /v1/models, not in the metric labels).
    private func modelName(base: URL) async -> String? {
        guard let object = (try? await fetchJSON(base: base, path: "v1/models")) ?? nil else {
            return nil
        }
        let entries = (object["data"] as? [[String: Any]]) ?? (object["models"] as? [[String: Any]])
        return entries?.first?["id"] as? String
    }

    /// "494.03M" / "7.6B" → parameters.
    static func parseParameterSize(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last, let value = Double(trimmed.dropLast()) else { return nil }
        switch last {
        case "B", "b": return value * 1_000_000_000
        case "M", "m": return value * 1_000_000
        case "K", "k": return value * 1_000
        default: return nil
        }
    }

    private func sample(from snapshot: PrometheusSnapshot, base: URL) -> InferenceSample {
        var sample = InferenceSample()
        sample.engine = snapshot.engine
        sample.endpoint = base.absoluteString
        sample.model = snapshot.modelNames.first
        sample.running = snapshot.activeRequests
        sample.waiting = snapshot.queuedRequests
        sample.runningTokens = snapshot.generationTokensRunning
        sample.promptTokens = snapshot.promptTokens
        // Cache hits travel with the prompt counter they describe. Without this
        // copy the metrics path left `cachedTokens` nil, the ledger stored 0,
        // and every hit-rate surface showed 0 % on a working cache.
        if let cached = snapshot.cachedTokens {
            sample.cachedTokens = cached
            if snapshot.promptTokens > 0 {
                sample.cacheHitPct = min(cached / snapshot.promptTokens * 100, 100)
            }
        }
        sample.generationTokens = snapshot.generationTokens
        // The engine's own decode clock — the denominator that cannot be diluted
        // by idle time. Without this copy the field existed but was always nil,
        // and every rate fell back to the wall clock.
        sample.decodeSeconds = snapshot.decodeSeconds > 0 ? snapshot.decodeSeconds : nil
        sample.requestsProcessed = snapshot.processedRequests
        sample.kvUsagePct = snapshot.kvUsagePct
        sample.acceptancePct = snapshot.specAcceptance
        sample.engineFatal = snapshot.engineFatal
        sample.stalledRequests = snapshot.stalledRequests
        // Latency percentiles, when the engine exports histograms. Copied as-is
        // (nil stays nil) so the panel can tell "no data" from "zero latency".
        sample.ttftMeanSeconds = snapshot.ttftMeanSeconds
        sample.ttftP95Seconds = snapshot.ttftP95Seconds
        sample.e2eP95Seconds = snapshot.e2eP95Seconds
        sample.itlP95Seconds = snapshot.itlP95Seconds
        return sample
    }

    /// Hyperflare's model card carries the only model identity and context the
    /// endpoint exposes: `/metrics` has no model label, and `/health` is just a
    /// status word. The OpenAI-compatible card has `id` (the serving alias),
    /// `max_model_len` and `architecture.modality`.
    ///
    /// Live: {id: "dgx-spark", max_model_len: 1048576,
    ///        architecture: {modality: "text+image->text"}}.
    static func mergeHyperflareModelCard(_ card: [String: Any], into sample: inout InferenceSample) {
        let entries = (card["data"] as? [[String: Any]]) ?? (card["models"] as? [[String: Any]])
        guard let first = entries?.first else { return }
        if let id = first["id"] as? String, !id.isEmpty { sample.model = id }
        if let context = number(first["max_model_len"]) { sample.contextLength = Int(context) }
        if let architecture = first["architecture"] as? [String: Any],
            let modality = architecture["modality"] as? String, !modality.isEmpty
        {
            sample.architecture = modality
        }
    }

    /// TensorFold splits its state in two: `/metrics` counts *finished* work, and
    /// `/health` says what is happening *now* (`streams.prefilling` / `decoding`).
    ///
    /// That split is the whole reason this merge exists. Through a decode-token
    /// counter alone, a box chewing a 300K-token prefill and a box sitting idle
    /// look identical — both report no tokens/s — and the first one is also the
    /// box at 96 % utilisation and 80 °C that reads as "nothing is wrong here".
    ///
    /// Live shape (spark-a, 2026-09-30):
    /// `{"ok":true,"busy":true,"inflight":4,"requests":111,"errors":0,
    ///   "prompt_tokens_total":6376989,"completion_tokens_total":37081,
    ///   "cached_tokens_total":5894016,"drafted_total":34531,
    ///   "accepted_total":25219,"streams":{"decoding":0,"prefilling":4,"max":4},
    ///   "context_length":1048576}`
    static func mergeTensorFoldHealth(_ health: [String: Any], into sample: inout InferenceSample) {
        // Current shape (new build, measured on the deployment 2026-10-30) — the
        // counters are *gone*; only live state is left:
        //   {"status":"ok","model":"dgx-spark","model_ids":["dgx-spark"],
        //    "max_batch_size":8,"warming":false,"memory":{},
        //    "live":{"connections":0,"waiting":0,
        //            "decode_tokens_per_second":0.0,
        //            "prefill_tokens_per_second":0.0}}
        //
        // The 2026-09 parser below read `completion_tokens_total` /
        // `cached_tokens_total` / `prefill_seconds_total` / `inflight` /
        // `streams` and matched **none** of them. That is how the prefill rate
        // became permanently "--" (`PrefillRateTracker` needs prompt + cached +
        // seconds, and two of the three went nil) and how the decode rate fell
        // back to boundary-published counters. Both shapes are read; `live` wins
        // wherever they overlap.
        if let live = health["live"] as? [String: Any] {
            if let rate = number(live["decode_tokens_per_second"]) {
                sample.decodeTPSNative = rate
                sample.capabilities.hasSpeed = true
            }
            if let rate = number(live["prefill_tokens_per_second"]) {
                sample.prefillTPSNative = rate
            }
            if let connections = number(live["connections"]) { sample.running = connections }
            if let waiting = number(live["waiting"]) { sample.waiting = waiting }
        }
        // The counters MUST come from here, not from `/metrics`.
        //
        // Measured on the live deployment (2026-10-01): with two requests
        // decoding, `tensorfold_completion_tokens_total` sat frozen at 82549 for
        // 6+ s per scrape while `/health` reported 83333 → 83705 over the same
        // window. The engine republishes the Prometheus snapshot on its own slower
        // schedule, so a delta taken from it is zero most of the time — which is
        // exactly why the menu bar showed no speed at all while the box was
        // decoding at ~45 tok/s.
        if let completion = number(health["completion_tokens_total"]) {
            sample.generationTokens = completion
        }
        if let prompts = number(health["prompt_tokens_total"]) {
            sample.promptTokens = prompts
        }
        if let inflight = number(health["inflight"]) {
            sample.running = inflight
        } else if let running = number(health["requests_running"]) {
            sample.running = running
        }
        if let streams = health["streams"] as? [String: Any] {
            sample.decoding = number(streams["decoding"])
            sample.prefilling = number(streams["prefilling"])
        }
        if let total = number(health["requests_total"]) {
            sample.requestsProcessed = total
        }
        if let oldest = number(health["oldest_s"]) {
            sample.oldestSeconds = oldest
        }
        if let prefillSeconds = number(health["prefill_seconds_total"]) {
            sample.prefillSeconds = prefillSeconds
        }
        if let cached = number(health["cached_tokens_total"]) {
            sample.cachedTokens = cached
        }
        if let prompts = sample.promptTokens, prompts > 0, let cached = sample.cachedTokens {
            sample.cacheHitPct = min(cached / prompts * 100, 100)
        }
        if let accepted = number(health["accepted_total"]),
            let drafted = number(health["drafted_total"]), drafted > 0
        {
            sample.acceptancePct = accepted / drafted * 100
        }
        if let context = number(health["context_length"]) {
            sample.contextLength = Int(context)
        }
    }

    /// oMLX `/api/status` → InferenceSample。
    ///
    /// 实测结构（oMLX server.py）：{status, version, uptime_seconds,
    /// models_discovered/loaded/loading, loaded_models[], default_model,
    /// active_requests, waiting_requests, total_requests,
    /// total_prompt_tokens, total_completion_tokens, total_cached_tokens,
    /// cache_efficiency, avg_prefill_tps, avg_generation_tps,
    /// model_memory_used, model_memory_max}。
    ///
    /// 关键口径（server_metrics.py `_build_snapshot`）：
    ///   avg_generation_tps = completion / generation_seconds
    ///   avg_prefill_tps    = (prompt − cached) / prefill_seconds
    ///   cache_efficiency   = cached / prompt × 100
    /// 累计时长不在响应里，从平均速率反推——还原的是引擎自己的计时器，不是墙钟。
    /// 计数只在请求结束时结算（record_request_complete），所以解码速率走
    /// `EngineDecodeRateTracker`（Δtokens ÷ Δgeneration_seconds）的边界口径。
    static func mergeOMLXStatus(_ status: [String: Any], into sample: inout InferenceSample) {
        if let loaded = status["loaded_models"] as? [String],
            let first = loaded.first, !first.isEmpty
        {
            sample.model = first
        } else if let defaultModel = status["default_model"] as? String,
            sample.model == nil, !defaultModel.isEmpty
        {
            sample.model = defaultModel
        }
        if let loaded = number(status["models_loaded"]) { sample.loadedModels = Int(loaded) }
        if let active = number(status["active_requests"]) { sample.running = active }
        if let waiting = number(status["waiting_requests"]) { sample.waiting = waiting }
        if let requests = number(status["total_requests"]) { sample.requestsProcessed = requests }
        if let prompt = number(status["total_prompt_tokens"]) { sample.promptTokens = prompt }
        if let completion = number(status["total_completion_tokens"]) { sample.generationTokens = completion }
        if let cached = number(status["total_cached_tokens"]) { sample.cachedTokens = cached }
        if let efficiency = number(status["cache_efficiency"]) {
            sample.cacheHitPct = min(max(efficiency, 0), 100)
        }
        // 累计计时的基线：空闲时显式写 0，让 EngineDecodeRateTracker /
        // PrefillRateTracker 从第一个样本就建立基线——否则首个请求完成时的
        // 速率会被丢掉（基线 nil → guard 不通过）。
        let completion = number(status["total_completion_tokens"])
        let genTPS = number(status["avg_generation_tps"]) ?? 0
        if let completion {
            if completion <= 0 { sample.decodeSeconds = 0 }
            else if genTPS > 0.5 { sample.decodeSeconds = completion / genTPS }
        }
        let prompt = number(status["total_prompt_tokens"])
        let cached = number(status["total_cached_tokens"]) ?? 0
        let prefillTPS = number(status["avg_prefill_tps"]) ?? 0
        if let prompt {
            let processed = prompt - cached
            if processed <= 0 { sample.prefillSeconds = 0 }
            else if prefillTPS > 0.5 { sample.prefillSeconds = processed / prefillTPS }
        }
        if let used = number(status["model_memory_used"]), used > 0 {
            sample.vramBytes = UInt64(max(used, 0))
            if let maxBytes = number(status["model_memory_max"]), maxBytes > 0 {
                sample.kvUsagePct = min(used / maxBytes * 100, 100)
            }
        }
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }
}
