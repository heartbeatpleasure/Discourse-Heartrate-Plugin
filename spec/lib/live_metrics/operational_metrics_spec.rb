# frozen_string_literal: true

RSpec.describe LiveMetrics::OperationalMetrics do
  after do
    minute = Time.now.to_i / 60
    # Only keys written by this test. Prevent aggregate counters leaking between
    # examples, while leaving unrelated operational data untouched.
    Discourse.redis.del("#{described_class::KEY_PREFIX}:#{minute}")
  end

  it "records provider reasons and timeout stages without account identifiers" do
    described_class.reconnect(provider: "hyperate", reason: "no_data")
    described_class.reconnect(provider: "hyperate", reason: "transport_error")
    described_class.transport_failure(provider: "hyperate", phase: "tls")
    described_class.recovery(provider: "hyperate", duration_ms: 250)
    summary = described_class.summary.fetch(:last_15m).fetch(:providers).fetch("hyperate")

    expect(summary.dig(:reconnects, "no_data")).to eq(1)
    expect(summary.dig(:reconnects, "transport_error")).to eq(1)
    expect(summary.dig(:transport_phases, "tls")).to eq(1)
    expect(summary[:average_recovery_ms]).to eq(250)
    expect(JSON.generate(summary)).not_to match(/account_id|device_id|heart_rate|username/)
  end

  it "counts API status classes and average response time" do
    described_class.api_request(endpoint: "directory", status: 200, duration_ms: 100)
    described_class.api_request(endpoint: "directory", status: 429, duration_ms: 300)
    described_class.api_request(endpoint: "directory", status: 503, duration_ms: 500)
    api = described_class.summary.dig(:last_15m, :api, "directory")

    expect(api).to include(requests: 3, http_429: 1, http_5xx: 1, average_ms: 300)
  end

  it "ignores unknown providers and endpoints" do
    expect(described_class.reconnect(provider: "secret-user", reason: "no_data")).to eq(false)
    expect(described_class.api_request(endpoint: "password", status: 500, duration_ms: 2)).to eq(false)
  end
end
