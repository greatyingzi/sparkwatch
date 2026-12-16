
import Foundation
import Testing

@testable import SparkWatchCore

// Captured from the live Hyperflare deployment on dgx-spark-00:
// flare 0.7.4, TP2 across two GB10 nodes, http://127.0.0.1:18000.
// The counters below were read at the same instant through GET /metrics.
private let hyperflareMetrics = """
flare_generated_tokens_total 362401
flare_prefill_tokens_total 841954
flare_cache_reused_tokens_total 20514677
flare_host_cache_reused_tokens_total 0
flare_active_requests 1
flare_pending_requests 0
flare_requests_completed_total 249
flare_total_kv_pages 72078
flare_free_kv_pages 36572
flare_accepted_draft_tokens_total 255495
flare_verification_draft_tokens_total 400353
flare_generated_tokens_last_minute 5991
flare_sleeping 0
"""

private let hyperflareModelCard = #"""
{"object":"list","data":[{"id":"dgx-spark","object":"model","created":1797388654,"owned_by":"local","root":"dsv41-1214-trellismx-235bpw-checkpoint","parent":null,"max_model_len":1048576,"architecture":{"modality":"text+image->text","input_modalities":["text","image"],"output_modalities":["text"]},"flare":{"vocab_size":129280,"max_concurrency":16}}]}
"""#

// Rank 0's process line from the live pair. --served-model-name dgx-spark is
// an alias; the staged core path names the actual model. Note the wildcard
// rendezvous bind, while rank 1 below joins the head's real address.
private let hyperflareHeadLine = """
/home/leon/.local/lib/flare-agent/flare run /home/leon/.cache/flare/cores/models/dsv41-1214-trellismx-235bpw-checkpoint/gb10-tp2-e66c9d9790b94386a17cc45c4de5694d-10754073/model.safetensors --core-cache /home/leon/.cache/flare/cores --rank 0 --rendezvous 0.0.0.0:29800 --memory-limit=-6GiB --max-concurrency 16 --mtp-draft-tokens 5 --mtp-adaptive-verification --tensor-parallel 2 --deployment gb10-tp2-cluster --host 127.0.0.1 --port 18000 --served-model-name dgx-spark --scheduler-policy balanced --gpus 0
"""

// Rank 1: no positional core path, no HTTP port, no served-model-name.
private let hyperflareWorkerLine = """
/home/leon/.local/lib/flare-agent/flare run --core-cache /home/leon/.cache/flare/cores --rank 1 --rendezvous 10.0.0.1:29800 --memory-limit=-6GiB --max-concurrency 16 --mtp-draft-tokens 5 --mtp-adaptive-verification --tensor-parallel 2 --deployment gb10-tp2-cluster --gpus 0
"""

@Suite("Hyperflare 引擎")
struct HyperflareEngineTests {
    @Test func parsesTheLiveMetricsShape() throws {
        let snapshot = try #require(PrometheusParser.parse(hyperflareMetrics))
        #expect(snapshot.engine == "Hyperflare")
        // Hyperflare labels no metric with the model name.
        #expect(snapshot.modelNames.isEmpty)

        // True live counters: sampled every 0.25 s during a request, both grew
        // before completion (unlike TensorFold's boundary-published totals).
        #expect(snapshot.generationTokens == 362_401)
        #expect(snapshot.promptTokens == 841_954 + 20_514_677)
        #expect(snapshot.cachedTokens == 20_514_677)
        #expect(snapshot.processedRequests == 249)

        #expect(snapshot.activeRequests == 1)
        #expect(snapshot.queuedRequests == 0)
        #expect(snapshot.nativeGenerationTPS == nil)
        #expect(snapshot.generationTokensRunning == nil)
        #expect(snapshot.decodeSeconds == 0)

        // 0.7.4 exports no active-request KV ratio; fall back to non-free pages.
        #expect(abs((snapshot.kvUsagePct ?? 0) - 35_506.0 / 72_078.0 * 100) < 0.001)
        // Accepted draft positions ÷ verified draft positions.
        #expect(abs((snapshot.specAcceptance ?? 0) - 255_495.0 / 400_353.0 * 100) < 0.001)
        #expect(PrometheusParser.looksLikeMetrics(hyperflareMetrics))
    }

    @Test func includesHostPrefixReuseInPromptAccounting() throws {
        let text = """
        flare_generated_tokens_total 10
        flare_prefill_tokens_total 75
        flare_cache_reused_tokens_total 100
        flare_host_cache_reused_tokens_total 25
        """
        let snapshot = try #require(PrometheusParser.parse(text))
        #expect(snapshot.cachedTokens == 125)
        #expect(snapshot.promptTokens == 200)
    }

    // Newer builds export the active-request pool ratio directly; it is the
    // authoritative figure and must not be replaced by the older derivation.
    @Test func prefersTheDirectKVUsageRatio() throws {
        let text = """
        flare_generated_tokens_total 10
        flare_prefill_tokens_total 20
        flare_total_kv_pages 100
        flare_free_kv_pages 90
        flare_kv_cache_usage_ratio 0.23
        """
        let snapshot = try #require(PrometheusParser.parse(text))
        #expect(abs((snapshot.kvUsagePct ?? 0) - 23) < 0.001)
    }

    @Test func probeReadsEngineAndModelCard() async throws {
        let transport = FakeTransport(responses: [
            "": ("ok", 200),
            "metrics": (hyperflareMetrics, 200),
            "v1/models": (hyperflareModelCard, 200),
        ])
        let sample = try await InferenceProbe(transport: transport).probe(baseURL: "http://box:18000")

        #expect(sample.engine == "Hyperflare")
        #expect(sample.model == "dgx-spark")
        #expect(sample.contextLength == 1_048_576)
        #expect(sample.architecture == "text+image->text")
        #expect(sample.running == 1)
        #expect(sample.waiting == 0)
        #expect(sample.generationTokens == 362_401)
        #expect(sample.promptTokens == 21_356_631)
        #expect(sample.cachedTokens == 20_514_677)
        #expect(abs((sample.cacheHitPct ?? 0) - 20_514_677.0 / 21_356_631.0 * 100) < 0.001)
        #expect(abs((sample.acceptancePct ?? 0) - 63.82) < 0.1)
        #expect(sample.kvUsagePct != nil)
        #expect(sample.capabilities.hasTokenCounters)
        #expect(sample.capabilities.hasRequestCounters)
        #expect(sample.capabilities.hasSpeed)
        #expect(sample.capabilities.hasModelDetail)
    }

    @Test func readsTheTP2OrbitPairAsOneTask() {
        let head = InferenceProcessParser.parse(lines: [hyperflareHeadLine])[0]
        let worker = InferenceProcessParser.parse(lines: [hyperflareWorkerLine])[0]

        #expect(head.kind == "hyperflare")
        #expect(head.nodeRank == 0)
        #expect(head.tensorParallel == 2)
        #expect(head.masterAddr == "0.0.0.0:29800")
        #expect(head.deploymentID == "gb10-tp2-cluster")
        #expect(head.port == 18000)
        #expect(head.headless == false)
        #expect(head.modelKey == "dsv41-1214-trellismx-235bpw-checkpoint")
        #expect(head.drafter == "MTP×5")
        #expect(head.servedModelName == nil)

        #expect(worker.kind == "hyperflare")
        #expect(worker.nodeRank == 1)
        #expect(worker.tensorParallel == 2)
        #expect(worker.masterAddr == "10.0.0.1:29800")
        #expect(worker.deploymentID == "gb10-tp2-cluster")
        #expect(worker.port == nil)
        #expect(worker.headless)
        #expect(worker.modelKey == nil)

        let tasks = ClusterTaskBuilder.build(nodes: [
            ("spark-00", "spark-00", [head]),
            ("spark-01", "spark-01", [worker]),
        ])
        #expect(tasks.count == 1)
        let task = tasks[0]
        #expect(task.model == "dsv41-1214-trellismx-235bpw-checkpoint")
        #expect(task.nodes == ["spark-00", "spark-01"])
        #expect(task.ranks["spark-00"] == 0)
        #expect(task.ranks["spark-01"] == 1)
        #expect(task.topologyLabel == "TP2 · 2 机")
        #expect(task.apiNode == "spark-00")
        #expect(task.apiURL == "http://spark-00:18000")
        #expect(task.drafter == "MTP×5")
        #expect(task.roleLabel(for: "spark-01") == "rank 1 · headless worker")
    }

    @Test func offersOnlyTheApiRankAsAnEndpoint() {
        let processes = InferenceProcessParser.parse(lines: [hyperflareHeadLine, hyperflareWorkerLine])
        let candidates = InferenceCandidates.build(listeners: [], processes: processes)
        #expect(candidates.count == 1)
        #expect(candidates[0].port == 18000)
        #expect(candidates[0].engine == "hyperflare")
        #expect(candidates[0].model == "dsv41-1214-trellismx-235bpw-checkpoint")
        #expect(candidates[0].isLoopbackOnly)
    }
}
