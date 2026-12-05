# frozen_string_literal: true

module ::LiveMetrics
  module StreamerCards
    module_function

    def available?
      SiteSetting.live_metrics_show_on_streamer_cards &&
        defined?(::Streamers::LiveStatus) &&
        ::Streamers::LiveStatus.respond_to?(:live_user_snapshot) &&
        SiteSetting.streamers_enabled
    end

    def live_snapshot(viewer)
      return nil unless available?
      return nil if viewer.nil? && SiteSetting.streamers_streams_page_requires_login

      snapshot = ::Streamers::LiveStatus.live_user_snapshot
      return nil unless snapshot.is_a?(Hash)
      return nil unless snapshot[:user_ids].is_a?(Array)
      return nil unless snapshot[:expires_at_ms].to_i > (Time.now.to_f * 1000).to_i

      snapshot
    rescue StandardError => e
      ::LiveMetrics::SafeLog.warn("streamer_card_status_failed", error: e)
      nil
    end
  end
end
