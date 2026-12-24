import Foundation
import Testing

@testable import SparkWatchCore

// oMLX（Apple Silicon MLX 推理服务）的响应形状取自 oMLX server.py 的真实路由：
//   /v1/models  → data[] 每项 owned_by == "omlx"（识别指纹）
//   /api/status → 会话累计计数 + 引擎平均速率（oMLX 没有 Prometheus /metrics）
// 字段口径（server_metrics.py `_build_snapshot`）：
//   avg_generation_tps = completion / generation_seconds
//   avg_prefill_tps    = (prompt − cached) / prefill_seconds
//   cache_efficiency   = cached / prompt × 100
@Suite("引擎适配：oMLX")
struct OMLXEngineTests {
    static let models = #"{"object":"list","data":[{"id":"Qwen4-35B-A3B-oQ4e-mtp","object":"model","owned_by":"omlx"}]}"#

    static let status = """
    {
      "status": "ok",
      "version": "0.0.0",
      "uptime_seconds": 1800.0,
      "models_discovered": 3,
      "models_loaded": 1,
      "models_loading": 0,
      "default_model": "Qwen4-35B-A3B-oQ4e-mtp",
      "loaded_models": ["Qwen4-35B-A3B-oQ4e-mtp"],
      "total_requests": 127,
      "active_requests": 2,
      "waiting_requests": 1,
      "total_prompt_tokens": 31840445,
      "total_completion_tokens": 109404,
      "total_cached_tokens": 31468526,
      "cache_efficiency": 98.8,
      "avg_prefill_tps": 485.4,
      "avg_generation_tps": 52.1,
      "model_memory_used": 33000000000,
      "model_memory_max": 48000000000
    }
    """

    @Test func detectsOMLXAndParsesStatus() async throws {
        let transport = FakeTransport(responses: [
            "": ("ok", 200),
            "metrics": (#"{"detail":"Not Found"}"#, 404),
            "v1/models": (Self.models, 200),
            "api/status": (Self.status, 200),
        ])
        let sample = try await InferenceProbe(transport: transport)
            .probe(baseURL: "http://127.0.0.1:8010")
        #expect(sample.engine == "oMLX")
        #expect(sample.model == "Qwen4-35B-A3B-oQ4e-mtp")
        #expect(sample.running == 2)
        #expect(sample.waiting == 1)
        #expect(sample.loadedModels == 1)
        #expect(sample.generationTokens == 109404)
        #expect(sample.promptTokens == 31840445)
        #expect(sample.cachedTokens == 31468526)
        #expect(sample.requestsProcessed == 127)
        #expect(sample.cacheHitPct == 98.8)
        #expect(sample.capabilities.hasTokenCounters)
        #expect(sample.capabilities.hasRequestCounters)
        #expect(sample.capabilities.hasSpeed)
        #expect(sample.capabilities.hasModelDetail)
        // 累计时长从平均速率反推：109404 / 52.1 ≈ 2099.9 s
        let decode = try #require(sample.decodeSeconds)
        #expect(abs(decode - 109404.0 / 52.1) < 0.01)
        // (31840445 − 31468526) / 485.4 ≈ 7666.0 s
        let prefill = try #require(sample.prefillSeconds)
        #expect(abs(prefill - Double(31840445 - 31468526) / 485.4) < 0.01)
    }

    /// /api/status 拿不到（例如 key 未配置导致 401）时仍按 /v1/models 指纹识别
    /// 引擎，但指标保持 nil，绝不编造零点。
    @Test func omLXWithoutStatusStillIdentifiesEngine() async throws {
        let transport = FakeTransport(responses: [
            "": ("ok", 200),
            "metrics": (#"{"detail":"Not Found"}"#, 404),
            "v1/models": (Self.models, 200),
            "api/status": (#"{"detail":"Invalid API key"}"#, 401),
        ])
        let sample = try await InferenceProbe(transport: transport)
            .probe(baseURL: "http://127.0.0.1:8010")
        #expect(sample.engine == "oMLX")
        #expect(sample.model == "Qwen4-35B-A3B-oQ4e-mtp")
        #expect(sample.generationTokens == nil)
        #expect(sample.decodeSeconds == nil)
    }
}
