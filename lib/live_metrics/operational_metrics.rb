# frozen_string_literal: true

# Privacy-safe, short-lived aggregate counters. No user, account, device, BPM,
# credentials or request identifiers are recorded. Collection must never stop
# a streaming session or prevent an API request from completing.
module ::LiveMetrics
  class OperationalMetrics
    KEY_PREFIX = "live_metrics:operational_metrics:v1"
    RETENTION_SECONDS = 26.hours.to_i
    WINDOWS_MINUTES = { last_15m: 15, last_1h: 60, last_24h: 1440 }.freeze
    PROVIDERS = %w[hyperate pulsoid].freeze
    API_ENDPOINTS = %w[directory badge_status live_preview user_cards].freeze
    REASONS = %w[
      no_data stream_ended token_refresh_due transport_stalled transport_error
      authorization_failed subscription_required scope_required rate_limited
      provider_unavailable configuration_error protocol_error unexpected_error unknown
    ].freeze
    TRANSPORT_PHASES = %w[tcp tls websocket_handshake active_socket unknown].freeze
    RECOVERY_REASONS = %w[
      transport_stalled transport_error authorization_failed rate_limited
      provider_unavailable configuration_error protocol_error unexpected_error
    ].freeze

    class << self
      def reconnect(provider:, reason:)
        provider = normalize(provider, PROVIDERS)
        return false unless provider

        write("reconnect:#{provider}:#{normalize(reason, REASONS) || 'unknown'}")
      end

      def transport_failure(provider:, phase:)
        provider = normalize(provider, PROVIDERS)
        return false unless provider

        write("transport:#{provider}:#{normalize(phase, TRANSPORT_PHASES) || 'unknown'}")
      end

      def recovery(provider:, duration_ms:)
        provider = normalize(provider, PROVIDERS)
        duration_ms = duration_ms.to_i
        return false unless provider && duration_ms >= 0 && duration_ms <= 86_400_000

        write("recovery:#{provider}:count" => 1, "recovery:#{provider}:total_ms" => duration_ms)
      end

      def api_request(endpoint:, status:, duration_ms:)
        endpoint = normalize(endpoint, API_ENDPOINTS)
        return false unless endpoint

        status = status.to_i
        duration = duration_ms.to_i.clamp(0, 60_000)
        values = {
          "api:#{endpoint}:count" => 1,
          "api:#{endpoint}:total_ms" => duration,
        }
        values["api:#{endpoint}:429"] = 1 if status == 429
        values["api:#{endpoint}:4xx"] = 1 if status >= 400 && status < 500
        values["api:#{endpoint}:5xx"] = 1 if status >= 500
        write(values)
      end

      def summary
        minute = Time.now.to_i / 60
        # Read one bounded, aggregate Redis hash per minute. Pipelining keeps
        # the admin-only refresh inexpensive even for the 24-hour window.
        raw = redis.pipelined do |pipeline|
          1440.times { |offset| pipeline.hgetall(key(minute - offset)) }
        end
        totals = {}
        WINDOWS_MINUTES.each do |name, count|
          window = Hash.new(0)
          raw.first(count).each do |minute_data|
            next unless minute_data.is_a?(Hash)

            minute_data.each { |field, value| window[field.to_s] += value.to_i }
          end
          totals[name] = formatted_window(window)
        end
        totals
      rescue => e
        ::LiveMetrics::SafeLog.warn("operational_metrics_read_failed", error: e)
        WINDOWS_MINUTES.transform_values { unavailable_window }
      end

      private

      def write(fields)
        fields = { fields => 1 } if fields.is_a?(String)
        key_name = key(Time.now.to_i / 60)
        redis.pipelined do |pipeline|
          fields.each { |field, value| pipeline.hincrby(key_name, field, value) }
          pipeline.expire(key_name, RETENTION_SECONDS)
        end
        true
      rescue => e
        ::LiveMetrics::SafeLog.warn("operational_metrics_write_failed", error: e)
        false
      end

      def formatted_window(data)
        {
          available: true,
          providers: PROVIDERS.each_with_object({}) do |provider, result|
            result[provider] = {
              reconnects: REASONS.each_with_object({}) { |reason, counts| counts[reason] = data["reconnect:#{provider}:#{reason}"] },
              transport_phases: TRANSPORT_PHASES.each_with_object({}) { |phase, counts| counts[phase] = data["transport:#{provider}:#{phase}"] },
              recovery_count: data["recovery:#{provider}:count"],
              average_recovery_ms: average(data["recovery:#{provider}:total_ms"], data["recovery:#{provider}:count"]),
            }
          end,
          api: API_ENDPOINTS.each_with_object({}) do |endpoint, result|
            count = data["api:#{endpoint}:count"]
            result[endpoint] = {
              requests: count,
              http_429: data["api:#{endpoint}:429"],
              http_4xx: data["api:#{endpoint}:4xx"],
              http_5xx: data["api:#{endpoint}:5xx"],
              average_ms: average(data["api:#{endpoint}:total_ms"], count),
            }
          end,
        }
      end

      def unavailable_window
        { available: false, providers: {}, api: {} }
      end

      def average(total, count)
        count.positive? ? (total.to_f / count).round : nil
      end

      def normalize(value, allowed)
        value = value.to_s
        value if allowed.include?(value)
      end

      def key(minute)
        "#{KEY_PREFIX}:#{minute}"
      end

      def redis
        Discourse.redis
      end
    end
  end
end
