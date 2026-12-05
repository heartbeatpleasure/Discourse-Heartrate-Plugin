# frozen_string_literal: true

# name: Discourse-Heartrate-Plugin
# about: Heartrate sharing
# version: 0.1.0
# authors: Chris
# url: https://github.com

add_admin_route "admin.live_metrics.title", "liveMetrics"

enabled_site_setting :live_metrics_enabled

module ::LiveMetrics
  PLUGIN_NAME = "Discourse-Heartrate-Plugin"

  def self.enabled_provider_names
    providers = []
    providers << ::LiveMetrics::ProviderAccount::PROVIDER_PULSOID if SiteSetting.live_metrics_pulsoid_enabled
    providers << ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE if SiteSetting.live_metrics_hyperate_enabled
    providers
  rescue
    []
  end
end

after_initialize do
  begin
    Rails.application.config.filter_parameters |= [
      :access_token,
      :refresh_token,
      :token,
      :client_secret,
      :code,
      :authorization,
      :cookie,
      :state,
      :api_key,
      :device_id,
      :error_description,
      :provider_response,
    ]
  rescue
    # Keep plugin boot resilient if Rails filter configuration is unavailable.
  end

  require_relative "lib/live_metrics/token_cipher"
  require_relative "lib/live_metrics/safe_log"
  require_relative "lib/live_metrics/provider_transport"
  require_relative "lib/live_metrics/request_rate_limiter"
  require_relative "lib/live_metrics/permissions"
  require_relative "lib/live_metrics/streamer_cards"
  require_relative "lib/live_metrics/pulsoid_client"
  require_relative "lib/live_metrics/pulsoid_streaming_client"
  require_relative "lib/live_metrics/hyperate_client"

  require_dependency File.expand_path("app/models/live_metrics/provider_account.rb", __dir__)
  require_dependency File.expand_path("app/models/live_metrics/activity.rb", __dir__)
  require_relative "lib/live_metrics/current_state_store"
  require_relative "lib/live_metrics/pulsoid_token_manager"
  require_relative "lib/live_metrics/user_lifecycle_cleanup"
  require_relative "lib/live_metrics/admin_event_log"
  require_relative "lib/live_metrics/operational_metrics"
  require_relative "lib/live_metrics/hyperate_streaming_registry"
  require_relative "lib/live_metrics/pulsoid_streaming_registry"
  require_relative "lib/live_metrics/refresh_coordinator"
  require_relative "lib/live_metrics/pulsoid_streaming_session"
  require_relative "lib/live_metrics/pulsoid_streaming_supervisor"
  require_relative "lib/live_metrics/pulsoid_streaming_demon"
  require_relative "lib/live_metrics/hyperate_streaming_session"
  require_relative "lib/live_metrics/hyperate_streaming_supervisor"
  require_relative "lib/live_metrics/hyperate_streaming_demon"
  require_relative "lib/live_metrics/admin_health"
  require_relative "lib/live_metrics/operational_alerts"
  require_relative "app/services/problem_check/live_metrics_operational_health"
  register_problem_check ProblemCheck::LiveMetricsOperationalHealth
  require_dependency File.expand_path(
    "app/jobs/regular/live_metrics/refresh_provider_account.rb",
    __dir__,
  )
  require_dependency File.expand_path(
    "app/jobs/scheduled/live_metrics/recover_refresh_loops.rb",
    __dir__,
  )
  require_dependency File.expand_path(
    "app/jobs/scheduled/live_metrics/clear_expired_activities.rb",
    __dir__,
  )
  require_dependency File.expand_path("app/controllers/live_metrics/page_controller.rb", __dir__)
  require_dependency File.expand_path("app/controllers/live_metrics/auth_controller.rb", __dir__)
  require_dependency File.expand_path("app/controllers/live_metrics/api_controller.rb", __dir__)
  require_dependency File.expand_path("app/controllers/live_metrics/admin_health_controller.rb", __dir__)
  require_dependency File.expand_path("app/controllers/live_metrics/admin_logs_controller.rb", __dir__)
  require_dependency File.expand_path("app/controllers/live_metrics/admin_activities_controller.rb", __dir__)

  ::LiveMetrics::Permissions.enforce_visibility_options!

  # Purge credentials, current state, refresh/stream ownership and audience
  # references while the user and provider account rows are still available.
  # The after-commit event below repeats the idempotent cleanup as a safety net.
  add_model_callback(::User, :before_destroy) do
    ::LiveMetrics::UserLifecycleCleanup.purge_user!(id, reason: "user_destroyed")
  end

  on(:user_destroyed) do |user|
    ::LiveMetrics::UserLifecycleCleanup.purge_user!(user, reason: "user_destroyed_confirmed")
  end

  on(:user_anonymized) do |args|
    user = args.is_a?(Hash) ? args[:user] : nil
    ::LiveMetrics::UserLifecycleCleanup.purge_user!(user, reason: "user_anonymized") if user.present?
  end

  on(:site_setting_changed) do |name, _old_value, _new_value|
    setting_name = name.to_sym
    if setting_name == :live_metrics_allowed_visibility_options
      ::LiveMetrics::Permissions.enforce_visibility_options!
    end

    next unless %i[
      live_metrics_enabled
      live_metrics_async_current_readings_enabled
      live_metrics_pulsoid_enabled
      live_metrics_pulsoid_streaming_enabled
      live_metrics_pulsoid_ws_url
      live_metrics_pulsoid_max_streams
      live_metrics_pulsoid_stream_transport_timeout_seconds
      live_metrics_pulsoid_client_id
      live_metrics_pulsoid_client_secret
      live_metrics_pulsoid_token_url
      live_metrics_pulsoid_validate_token_url
      live_metrics_hyperate_enabled
      live_metrics_hyperate_streaming_enabled
      live_metrics_hyperate_max_streams
      live_metrics_hyperate_stream_stall_timeout_seconds
      live_metrics_hyperate_api_key
      live_metrics_hyperate_ws_url
    ].include?(setting_name)

    ::LiveMetrics::RefreshCoordinator.sync_all
  end

  register_demon_process(::LiveMetrics::HypeRateStreamingDemon)
  register_demon_process(::LiveMetrics::PulsoidStreamingDemon)

  Discourse::Application.routes.append do
    get "/admin/plugins/live-metrics" => "admin/plugins#index", constraints: AdminConstraint.new
    get "/admin/plugins/live-metrics-health" => "admin/plugins#index", constraints: AdminConstraint.new
    get "/admin/plugins/live-metrics-logs" => "admin/plugins#index", constraints: AdminConstraint.new
    get "/admin/plugins/live-metrics/health" => "live_metrics/admin_health#index",
        defaults: { format: :json },
        constraints: AdminConstraint.new
    delete "/admin/plugins/live-metrics/activities/:username" => "live_metrics/admin_activities#destroy",
        defaults: { format: :json },
        constraints: AdminConstraint.new
    get "/admin/plugins/live-metrics/logs" => "live_metrics/admin_logs#index",
        defaults: { format: :json },
        constraints: AdminConstraint.new

    get "/live-metrics" => "live_metrics/page#index"

    # Keep an API-prefixed connect alias because /live-metrics/api/* is known to
    # route correctly on Discourse installs where deeper frontend page paths may
    # be claimed by the Ember fallback before OAuth can start. The legacy auth
    # path stays available for backwards compatibility and as the registered
    # OAuth callback path.
    get "/live-metrics/api/connect/pulsoid" => "live_metrics/auth#pulsoid_start"
    get "/live-metrics/auth/pulsoid/start" => "live_metrics/auth#pulsoid_start"
    get "/live-metrics/auth/pulsoid/callback" => "live_metrics/auth#pulsoid_callback"
    delete "/live-metrics/auth/pulsoid" => "live_metrics/auth#pulsoid_disconnect", defaults: { format: :json }

    put "/live-metrics/api/connect/hyperate" => "live_metrics/api#connect_hyperate", defaults: { format: :json }
    patch "/live-metrics/api/connect/hyperate" => "live_metrics/api#connect_hyperate", defaults: { format: :json }
    delete "/live-metrics/api/connect/hyperate" => "live_metrics/api#disconnect_hyperate", defaults: { format: :json }

    get "/live-metrics/api/config" => "live_metrics/api#plugin_config", defaults: { format: :json }
    get "/live-metrics/api/me" => "live_metrics/api#me", defaults: { format: :json }
    put "/live-metrics/api/me/activity" => "live_metrics/api#update_activity", defaults: { format: :json }
    delete "/live-metrics/api/me/activity" => "live_metrics/api#clear_activity", defaults: { format: :json }
    get "/live-metrics/api/user-search" => "live_metrics/api#user_search", defaults: { format: :json }
    put "/live-metrics/api/accounts/:provider/audience-users" => "live_metrics/api#add_audience_user", defaults: { format: :json }
    delete "/live-metrics/api/accounts/:provider/audience-users" => "live_metrics/api#remove_audience_user", defaults: { format: :json }
    put "/live-metrics/api/me/settings" => "live_metrics/api#update_me", defaults: { format: :json }
    patch "/live-metrics/api/me/settings" => "live_metrics/api#update_me", defaults: { format: :json }
    put "/live-metrics/api/accounts/:provider/settings" => "live_metrics/api#update_account", defaults: { format: :json }
    patch "/live-metrics/api/accounts/:provider/settings" => "live_metrics/api#update_account", defaults: { format: :json }
    put "/live-metrics/api/accounts/:provider/activate" => "live_metrics/api#activate_account", defaults: { format: :json }
    patch "/live-metrics/api/accounts/:provider/activate" => "live_metrics/api#activate_account", defaults: { format: :json }
    put "/live-metrics/api/accounts/:provider/reconnect" => "live_metrics/api#reconnect_account", defaults: { format: :json }
    get "/live-metrics/api/live-preview" => "live_metrics/api#live_preview", defaults: { format: :json }
    get "/live-metrics/api/directory" => "live_metrics/api#directory", defaults: { format: :json }
    get "/live-metrics/api/status" => "live_metrics/api#badge_status", defaults: { format: :json }
    get "/live-metrics/api/user-cards" => "live_metrics/api#user_cards", defaults: { format: :json }
    get "/live-metrics/api/users/:username" => "live_metrics/api#user", defaults: { format: :json }
  end
end
