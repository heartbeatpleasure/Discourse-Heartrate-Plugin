# frozen_string_literal: true

module ::LiveMetrics
  class ApiController < ::ApplicationController
    USER_CARD_BATCH_LIMIT = 50
    USER_SEARCH_LIMIT = 10
    LIVE_PAYLOAD_UNSET = Object.new.freeze
    RATE_LIMIT_ACTIONS = {
      "user_search" => :user_search,
      "connect_hyperate" => :provider_connect,
      "disconnect_hyperate" => :provider_disconnect,
      "add_audience_user" => :audience_mutation,
      "remove_audience_user" => :audience_mutation,
      "update_me" => :settings_mutation,
      "update_account" => :settings_mutation,
      "update_activity" => :settings_mutation,
      "clear_activity" => :settings_mutation,
      "activate_account" => :settings_mutation,
      "reconnect_account" => :provider_reconnect,
      "directory" => :directory,
      "badge_status" => :badge_status,
      "user_cards" => :user_cards,
    }.freeze

    requires_plugin ::LiveMetrics::PLUGIN_NAME

    skip_before_action :check_xhr, raise: false

    # Track only aggregate status/latency for public read endpoints. The
    # callback wraps authorization and rate-limit failures as well.
    prepend_around_action :measure_public_api, only: %i[directory badge_status live_preview user_cards]

    before_action :ensure_enabled
    before_action :ensure_logged_in, only: %i[me live_preview update_me update_account activate_account reconnect_account connect_hyperate disconnect_hyperate user_search add_audience_user remove_audience_user update_activity clear_activity]
    before_action :ensure_logged_in, only: %i[plugin_config directory badge_status], if: -> { SiteSetting.live_metrics_require_login_to_view_page }
    before_action :enforce_request_rate_limit, only: RATE_LIMIT_ACTIONS.keys.map(&:to_sym)
    before_action :ensure_can_view, only: %i[plugin_config me live_preview directory badge_status user_cards user]
    before_action :ensure_can_share, only: %i[update_me update_account activate_account reconnect_account connect_hyperate user_search add_audience_user remove_audience_user update_activity clear_activity]

    # NOTE: do not name this action `config`; ActionController already has
    # a `config` method and Discourse plugin controllers can fail hard when
    # routes point at an action with that name. Keep the public URL as
    # /live-metrics/api/config, but route it to plugin_config internally.
    def plugin_config
      live_metrics_render_json(
        enabled: SiteSetting.live_metrics_enabled,
        directory_enabled: SiteSetting.live_metrics_directory_enabled,
        statistics_enabled: SiteSetting.live_metrics_statistics_enabled,
        database_ready: provider_accounts_table_ready?,
        poll_interval_seconds: SiteSetting.live_metrics_poll_interval_seconds.to_i,
        live_threshold_seconds: SiteSetting.live_metrics_live_threshold_seconds.to_i,
        providers: provider_config_payload,
        visibility_options: visibility_options,
        activities: ::LiveMetrics::Activity.config,
        permissions: {
          can_view: ::LiveMetrics::Permissions.can_view?(guardian),
          can_share: ::LiveMetrics::Permissions.can_share?(guardian)
        }
      )
    end

    def me
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      ensure_active_account_for_user!(current_user)
      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    end


    def update_activity
      return live_metrics_render_error("activity_disabled", status: 403) unless ::LiveMetrics::Activity.enabled?
      return live_metrics_render_error("not_connected", status: 422) unless active_current_account&.connected?
      return live_metrics_render_error("database_not_ready", status: 503) unless ::LiveMetrics::Activity.table_exists?

      custom = params[:custom].to_s == "true"
      label = params[:label].to_s.strip
      if custom
        return live_metrics_render_error("custom_activity_disabled", status: 422) unless SiteSetting.live_metrics_activity_custom_enabled
        label = ::LiveMetrics::Activity.normalize_text(params[:text], required: true)
        details = nil
      else
        unless ::LiveMetrics::Activity.options.include?(label)
          return live_metrics_render_error("invalid_activity", status: 422, message: "Choose a valid activity.")
        end
        details =
          if SiteSetting.live_metrics_activity_details_enabled
            ::LiveMetrics::Activity.normalize_text(params[:details])
          else
            nil
          end
      end

      expires_at = ::LiveMetrics::Activity.expiry_for(label, params[:duration_minutes])
      activity = ::LiveMetrics::Activity.find_or_initialize_by(user_id: current_user.id)
      activity.assign_attributes(activity_name: label, details: details, is_custom: custom, expires_at: expires_at, duration_minutes: expires_at ? ((expires_at - Time.zone.now) / 60).round : 0)
      activity.save!
      live_metrics_render_json(activity: activity.public_payload)
    rescue ArgumentError => e
      live_metrics_render_error("invalid_activity", status: 422, message: e.message)
    end

    def clear_activity
      ::LiveMetrics::Activity.where(user_id: current_user.id).delete_all if ::LiveMetrics::Activity.table_exists?
      live_metrics_render_json(activity: nil)
    end

    def user_search
      query = params[:q].to_s.strip
      return live_metrics_render_json(users: []) if query.length < 2

      escaped = ActiveRecord::Base.sanitize_sql_like(query.downcase)
      users = ::User
        .where(active: true, staged: false)
        .where.not(id: current_user.id)
        .where("username_lower LIKE :query OR LOWER(COALESCE(name, '')) LIKE :query", query: "%#{escaped}%")

      # Staff always retain access and therefore cannot meaningfully be blocked.
      # Excluding them here keeps the UI honest, while the write endpoint below
      # independently enforces the same rule.
      users = users.where(admin: false, moderator: false) if params[:mode].to_s == "blocked"

      users = users
        .order(:username_lower)
        .limit(USER_SEARCH_LIMIT)

      live_metrics_render_json(users: users.map { |user| audience_user_payload(user) })
    end

    def add_audience_user
      account = owned_provider_account!
      return if performed? || account.blank?
      mode = audience_mode!
      return if performed? || mode.blank?
      target = audience_target_user!
      return if performed? || target.blank?

      if mode == "blocked" && target.staff?
        return live_metrics_render_error(
          "staff_cannot_be_blocked",
          status: 422,
          message: "Staff members always retain access and cannot be added to the blocked list.",
        )
      end

      account.with_lock do
        specific_ids = normalized_audience_ids(account.specific_user_ids)
        blocked_ids = normalized_blocked_audience_ids(account.blocked_user_ids)
        destination = mode == "specific" ? specific_ids : blocked_ids
        opposite = mode == "specific" ? blocked_ids : specific_ids

        unless destination.include?(target.id)
          if destination.length >= ::LiveMetrics::ProviderAccount::MAX_AUDIENCE_USERS
            return live_metrics_render_error("audience_limit_reached", status: 422, message: "You can add up to #{::LiveMetrics::ProviderAccount::MAX_AUDIENCE_USERS} users to each list.")
          end
          destination << target.id
        end
        opposite.delete(target.id)

        account.specific_user_ids = mode == "specific" ? destination : opposite
        account.blocked_user_ids = mode == "blocked" ? destination : opposite
        account.save!
      end

      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    end

    def remove_audience_user
      account = owned_provider_account!
      return if performed? || account.blank?
      mode = audience_mode!
      return if performed? || mode.blank?
      target = audience_target_user!
      return if performed? || target.blank?

      account.with_lock do
        column = mode == "specific" ? :specific_user_ids : :blocked_user_ids
        ids =
          if mode == "blocked"
            normalized_blocked_audience_ids(account.public_send(column))
          else
            normalized_audience_ids(account.public_send(column))
          end
        ids.delete(target.id)
        account.public_send("#{column}=", ids)
        account.save!
      end

      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    end

    def live_preview
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      account = active_current_account
      payload = {
        account: account ? account_payload(account, include_user: false, include_live: true, include_statistics: false, surface: :self) : nil,
        generated_at: Time.zone.now.iso8601
      }

      live_metrics_render_json(payload)
    end

    # Backwards-compatible settings endpoint. When no provider is supplied, the
    # active connected account is updated. Newer frontend code uses update_account
    # so multiple providers can be managed independently.
    def update_me
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      account = current_provider_account(params[:provider].presence || active_current_account&.provider || preferred_account_provider)
      return live_metrics_render_error("not_connected", status: 404) if account.blank?

      apply_account_settings!(account)
      return if performed?

      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    end

    def update_account
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      provider = normalize_provider(params[:provider])
      return live_metrics_render_error("invalid_provider", status: 422) if provider.blank?

      account = current_provider_account(provider)
      return live_metrics_render_error("not_connected", status: 404) if account.blank?

      apply_account_settings!(account)
      return if performed?

      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    end

    def activate_account
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      provider = normalize_provider(params[:provider])
      return live_metrics_render_error("invalid_provider", status: 422, message: "Choose a valid heartrate provider.") if provider.blank?

      account = current_provider_account(provider)
      return live_metrics_render_error("not_connected", status: 404, message: "Connect this provider before making it active.") if account.blank? || !account.connected?
      return live_metrics_render_error("provider_disabled", status: 404, message: "This provider is currently disabled.") unless ::LiveMetrics.enabled_provider_names.include?(provider)

      account.activate!
      ::LiveMetrics::RefreshCoordinator.sync_user(current_user.id)
      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false))
    rescue ActiveRecord::RecordInvalid => e
      live_metrics_render_error("activate_failed", status: 422, message: e.record.errors.full_messages.join(", ").presence || "The active provider could not be changed.")
    rescue => e
      ::LiveMetrics::SafeLog.warn("activate_provider_failed", error: e, user_id: current_user&.id, provider: normalize_provider(params[:provider]) || "unknown")
      live_metrics_render_error("activate_failed", status: 422, message: "The active provider could not be changed.")
    end

    def reconnect_account
      return live_metrics_render_error("database_not_ready", status: 503, message: database_not_ready_message) unless provider_accounts_table_ready?

      provider = normalize_provider(params[:provider])
      return live_metrics_render_error("invalid_provider", status: 422, message: "Choose a valid heartrate provider.") if provider.blank?
      return live_metrics_render_error("provider_disabled", status: 404, message: "This provider is currently disabled.") unless ::LiveMetrics.enabled_provider_names.include?(provider)

      account = current_provider_account(provider)
      return live_metrics_render_error("not_connected", status: 404, message: "Connect this provider before reconnecting it.") if account.blank? || !account.connected?
      return live_metrics_render_error("provider_not_active", status: 422, message: "Make this provider active before reconnecting it.") unless account.active?
      unless ::LiveMetrics::RefreshCoordinator.async_enabled?
        return live_metrics_render_error(
          "reconnect_unavailable",
          status: 422,
          message: "Manual reconnect is unavailable while background heartrate readings are disabled.",
        )
      end

      restarted = ::LiveMetrics::RefreshCoordinator.restart(account)
      unless restarted
        return live_metrics_render_error(
          "reconnect_failed",
          status: 503,
          message: "The provider connection could not be restarted. Please try again.",
        )
      end

      ::LiveMetrics::AdminEventLog.record(
        provider: provider,
        event: "stream_reconnect",
        result: "success",
        severity: "info",
        client_context: ::LiveMetrics::AdminEventLog.client_context_for(request),
      )

      payload = current_user_payload(include_live: false, include_statistics: false)
      live_metrics_render_json(payload.merge(reconnected: true, provider: provider))
    rescue => e
      ::LiveMetrics::SafeLog.warn(
        "manual_provider_reconnect_failed",
        error: e,
        user_id: current_user&.id,
        provider: normalize_provider(params[:provider]) || "unknown",
      )
      live_metrics_render_error(
        "reconnect_failed",
        status: 503,
        message: "The provider connection could not be restarted. Please try again.",
      )
    end

    def connect_hyperate
      unless provider_accounts_table_ready?
        record_hyperate_admin_event(
          event: "provider_connect",
          result: "database_not_ready",
          severity: "error",
        )
        return live_metrics_render_error(
          "database_not_ready",
          status: 503,
          message: database_not_ready_message,
        )
      end

      unless SiteSetting.live_metrics_hyperate_enabled
        record_hyperate_admin_event(
          event: "provider_connect",
          result: "disabled",
          severity: "warning",
        )
        return live_metrics_render_error("hyperate_disabled", status: 404)
      end

      unless ::LiveMetrics::HypeRateClient.configured?
        record_hyperate_admin_event(
          event: "provider_connect",
          result: "not_configured",
          severity: "warning",
        )
        return live_metrics_render_error(
          "hyperate_not_configured",
          status: 422,
          message: "HypeRate is enabled, but its API key or secure WebSocket URL is not configured correctly.",
        )
      end

      device_id = ::LiveMetrics::HypeRateClient.normalize_device_id(params[:device_id])
      unless ::LiveMetrics::HypeRateClient.valid_device_id?(device_id)
        record_hyperate_admin_event(
          event: "provider_connect",
          result: "invalid_device_id",
          severity: "warning",
        )
        return live_metrics_render_error(
          "invalid_hyperate_device_id",
          status: 422,
          message: "Enter a valid HypeRate device ID.",
        )
      end

      account = ::LiveMetrics::ProviderAccount.find_or_initialize_by(
        user_id: current_user.id,
        provider: ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE
      )
      new_connection = account.new_record?

      if account.persisted? && ::LiveMetrics::RefreshCoordinator.async_enabled?
        ::LiveMetrics::RefreshCoordinator.stop(account, clear_fetch_lock: false)
      end

      account.provider_uid = device_id
      account.display_name = "HypeRate #{masked_device_id(device_id)}"
      account.profile_hash = { "device_id_last4" => device_id.last(4) }
      if new_connection
        account.assign_attributes(::LiveMetrics::Permissions.new_connection_sharing_defaults)
      end
      account.access_token_cipher = nil
      account.refresh_token_cipher = nil
      account.token_expires_at = nil
      account.scopes = nil
      account.last_error = nil
      account.save!
      account.activate!
      if ::LiveMetrics::RefreshCoordinator.async_enabled?
        ::LiveMetrics::RefreshCoordinator.start(account, replace: true)
      end
      ::LiveMetrics::RefreshCoordinator.sync_user(current_user.id)

      record_hyperate_admin_event(event: "provider_connect", result: "success")
      live_metrics_render_json(current_user_payload(include_live: false, include_statistics: false), status: 200)
    rescue
      record_hyperate_admin_event(
        event: "provider_connect",
        result: "connect_failed",
        severity: "error",
      )
      raise
    end

    def disconnect_hyperate
      unless provider_accounts_table_ready?
        record_hyperate_admin_event(
          event: "provider_disconnect",
          result: "database_not_ready",
          severity: "error",
        )
        return live_metrics_render_error(
          "database_not_ready",
          status: 503,
          message: database_not_ready_message,
        )
      end

      account = ::LiveMetrics::ProviderAccount.find_by(
        user_id: current_user.id,
        provider: ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE
      )
      was_active = account&.active?
      ::LiveMetrics::RefreshCoordinator.stop(account) if account.present?
      account&.destroy!
      activate_fallback_account_for_user!(current_user) if was_active
      ::LiveMetrics::RefreshCoordinator.sync_user(current_user.id)

      record_hyperate_admin_event(
        event: "provider_disconnect",
        result: "disconnected",
      )
      live_metrics_render_json(disconnected: true)
    rescue
      record_hyperate_admin_event(
        event: "provider_disconnect",
        result: "disconnect_failed",
        severity: "error",
      )
      raise
    end

    # Lightweight personalized count for navigation badges. It deliberately
    # reuses the exact directory selection path so the badge always represents
    # the members this viewer would see on the Heartrate overview.
    def badge_status
      database_ready = provider_accounts_table_ready?
      directory_enabled = SiteSetting.live_metrics_directory_enabled

      unless directory_enabled && database_ready
        return live_metrics_render_json(
          live: false,
          count: 0,
          live_threshold_seconds: SiteSetting.live_metrics_live_threshold_seconds.to_i,
          generated_at: Time.zone.now.iso8601,
          directory_enabled: directory_enabled,
          database_ready: database_ready,
        )
      end

      count = visible_live_directory_entries(current_state_only: true).length
      live_metrics_render_json(
        live: count.positive?,
        count: count,
        live_threshold_seconds: SiteSetting.live_metrics_live_threshold_seconds.to_i,
        generated_at: Time.zone.now.iso8601,
        directory_enabled: true,
        database_ready: true,
      )
    end

    def directory
      raise Discourse::NotFound unless SiteSetting.live_metrics_directory_enabled

      unless provider_accounts_table_ready?
        return live_metrics_render_json(users: [], generated_at: Time.zone.now.iso8601, database_ready: false)
      end

      visible_entries = visible_live_directory_entries
      activities = ::LiveMetrics::Activity.active_for_users(visible_entries.map { |account, _| account.user_id })
      rows = visible_entries.map do |account, live|
        account_payload(
          account,
          include_user: true,
          include_live: true,
          include_statistics: false,
          surface: :directory,
          live_override: live,
          activity_override: activities[account.user_id],
        )
      end

      rows.sort_by! { |row| live_sort_key(row[:live]) }
      live_metrics_render_json(users: rows, generated_at: Time.zone.now.iso8601)
    end

    # Returns a deliberately minimal, batched payload for user-card surfaces.
    # Missing, stale, unauthorized, or non-opted-in readings are all omitted so
    # the response does not reveal whether a user has connected a provider.
    def user_cards
      unless provider_accounts_table_ready?
        return live_metrics_render_json(readings: [], generated_at: Time.zone.now.iso8601, database_ready: false)
      end

      popup_usernames = normalized_usernames_param(:usernames)
      directory_usernames = normalized_usernames_param(:directory_usernames)
      streamer_usernames = normalized_usernames_param(:streamer_usernames)
      requested_usernames = (popup_usernames + directory_usernames + streamer_usernames).uniq.first(USER_CARD_BATCH_LIMIT)

      if requested_usernames.blank?
        return live_metrics_render_json(readings: [], generated_at: Time.zone.now.iso8601)
      end

      users_by_username = ::User
        .where(username_lower: requested_usernames)
        .select(:id, :username, :username_lower)
        .index_by(&:username_lower)

      accounts_by_user_id = ::LiveMetrics::ProviderAccount
        .enabled_providers
        .active
        .where(user_id: users_by_username.values.map(&:id))
        .includes(:user)
        .order(updated_at: :desc)
        .each_with_object({}) { |account, memo| memo[account.user_id] ||= account }

      # Only resolve live-stream status when a requested account is otherwise
      # eligible. The optional integration fails closed without affecting the
      # existing popup and directory surfaces.
      streamer_usernames = streamer_usernames.select do |username|
        user = users_by_username[username]
        user && can_view_account?(accounts_by_user_id[user.id], surface: :streamer_card)
      end
      stream_snapshot = ::LiveMetrics::StreamerCards.live_snapshot(current_user) if streamer_usernames.present?
      live_user_ids = stream_snapshot ? stream_snapshot[:user_ids] : []
      streamer_usernames.select! { |username| live_user_ids.include?(users_by_username[username].id) }

      visible_accounts = accounts_by_user_id.values.select do |account|
        username_lower = account.user&.username_lower
        next false if username_lower.blank?

        (popup_usernames.include?(username_lower) && can_view_account?(account, surface: :user_card)) ||
          (directory_usernames.include?(username_lower) && can_view_account?(account, surface: :directory)) ||
          streamer_usernames.include?(username_lower)
      end
      live_by_account_id = live_payloads_for(visible_accounts)
      activities_by_user_id = ::LiveMetrics::Activity.active_for_users(visible_accounts.map(&:user_id))
      readings = []
      append_user_card_readings!(
        readings,
        popup_usernames,
        users_by_username,
        accounts_by_user_id,
        live_by_account_id,
        activities_by_user_id,
        :user_card,
      )
      append_user_card_readings!(
        readings,
        directory_usernames,
        users_by_username,
        accounts_by_user_id,
        live_by_account_id,
        activities_by_user_id,
        :directory,
      )
      append_user_card_readings!(
        readings,
        streamer_usernames,
        users_by_username,
        accounts_by_user_id,
        live_by_account_id,
        {},
        :streamer_card,
        expires_at_ms: stream_snapshot&.dig(:expires_at_ms),
      )

      live_metrics_render_json(readings: readings, generated_at: Time.zone.now.iso8601)
    end

    def user
      user = ::User.find_by(username_lower: params[:username].to_s.downcase)
      raise Discourse::NotFound if user.blank?

      account = ::LiveMetrics::ProviderAccount.enabled_providers.active.profile_enabled.find_by(user_id: user.id)
      raise Discourse::NotFound if account.blank? || !can_view_account?(account, surface: :profile)

      live_metrics_render_json(account_payload(account, include_user: true, include_live: true, include_statistics: false, surface: :profile))
    end

    private

    def measure_public_api
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      failed_status = nil
      begin
        yield
      rescue RateLimiter::LimitExceeded
        failed_status = 429
        raise
      rescue Discourse::NotLoggedIn, Discourse::InvalidAccess
        failed_status = 403
        raise
      rescue Discourse::NotFound
        failed_status = 404
        raise
      rescue StandardError
        failed_status = 500
        raise
      ensure
        duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        ::LiveMetrics::OperationalMetrics.api_request(
          endpoint: action_name,
          status: failed_status || response.status,
          duration_ms: duration_ms,
        )
      end
    end

    def enforce_request_rate_limit
      limiter_action = RATE_LIMIT_ACTIONS.fetch(action_name)
      ::LiveMetrics::RequestRateLimiter.perform!(
        limiter_action,
        user: current_user,
        request: request,
      )
    end

    def live_metrics_render_json(payload = nil, status: 200, **keyword_payload)
      payload = keyword_payload if payload.nil?
      payload = {} if payload.nil?
      render json: payload, status: status
    end

    def live_metrics_render_error(error_key, status: 422, message: nil)
      live_metrics_render_json({ error: error_key, message: message || error_key }, status: status)
    end

    def ensure_enabled
      raise Discourse::NotFound unless SiteSetting.live_metrics_enabled
    end

    def ensure_can_view
      raise Discourse::NotFound unless ::LiveMetrics::Permissions.can_view?(guardian)
    end

    def ensure_can_share
      return if ::LiveMetrics::Permissions.can_share?(guardian)

      if action_name == "connect_hyperate"
        record_hyperate_admin_event(
          event: "provider_connect",
          result: "sharing_denied",
          severity: "warning",
        )
      end

      live_metrics_render_error(
        "sharing_not_allowed",
        status: 403,
        message: "Your account is not allowed to connect or share heartrate data."
      )
    end

    def record_hyperate_admin_event(event:, result:, severity: "info")
      ::LiveMetrics::AdminEventLog.record(
        provider: "hyperate",
        event: event,
        result: result,
        severity: severity,
        client_context: ::LiveMetrics::AdminEventLog.client_context_for(request),
      )
    end

    def provider_config_payload
      {
        pulsoid: {
          enabled: SiteSetting.live_metrics_pulsoid_enabled,
          configured: ::LiveMetrics::PulsoidClient.configured?,
          connect_url: "/live-metrics/api/connect/pulsoid",
          connect_type: "oauth",
          label: "Pulsoid",
          reconnect_supported: ::LiveMetrics::RefreshCoordinator.async_enabled?,
        },
        hyperate: {
          enabled: SiteSetting.live_metrics_hyperate_enabled,
          configured: ::LiveMetrics::HypeRateClient.configured?,
          connect_url: "/live-metrics/api/connect/hyperate",
          connect_type: "device_id",
          label: "HypeRate",
          reconnect_supported: ::LiveMetrics::RefreshCoordinator.async_enabled?,
        }
      }
    end

    def current_provider_account(provider)
      provider = normalize_provider(provider)
      return nil if current_user.blank? || provider.blank? || !provider_accounts_table_ready?

      ::LiveMetrics::ProviderAccount.find_by(user_id: current_user.id, provider: provider)
    rescue ActiveRecord::StatementInvalid => e
      ::LiveMetrics::SafeLog.warn("provider_account_lookup_failed", error: e, user_id: current_user&.id, provider: provider || "unknown")
      nil
    end

    def current_accounts
      return [] if current_user.blank? || !provider_accounts_table_ready?

      ::LiveMetrics::ProviderAccount
        .where(user_id: current_user.id, provider: ::LiveMetrics.enabled_provider_names)
        .order(active: :desc, updated_at: :desc, provider: :asc)
        .to_a
    rescue ActiveRecord::StatementInvalid => e
      ::LiveMetrics::SafeLog.warn("provider_accounts_lookup_failed", error: e, user_id: current_user&.id)
      []
    end

    def provider_accounts_table_ready?
      ::LiveMetrics::ProviderAccount.table_exists? &&
        %w[active show_on_user_card show_on_streamer_card].all? { |column| ::LiveMetrics::ProviderAccount.column_names.include?(column) }
    rescue => e
      ::LiveMetrics::SafeLog.warn("provider_account_table_check_failed", error: e)
      false
    end

    def current_user_payload(include_live:, include_statistics:)
      accounts = current_accounts.map do |account|
        account_payload(account, include_user: false, include_live: include_live && account.active?, include_statistics: include_statistics && account.active?, surface: :self)
      end

      active_account = accounts.find { |account| account[:active] } || accounts.first

      {
        user: user_payload(current_user),
        account: active_account,
        active_provider: active_account&.dig(:provider),
        accounts: accounts,
        activity: ::LiveMetrics::Activity.current_for(current_user)&.public_payload,
      }
    end

    def preferred_account_provider
      current_accounts.first&.provider
    end

    def active_current_account
      ensure_active_account_for_user!(current_user)
      current_accounts.find(&:active?)
    end

    def ensure_active_account_for_user!(user)
      return if user.blank? || !provider_accounts_table_ready?

      accounts = ::LiveMetrics::ProviderAccount
        .where(user_id: user.id, provider: ::LiveMetrics.enabled_provider_names)
        .select(&:connected?)

      return if accounts.blank?
      return if accounts.any?(&:active?)

      activated = accounts.max_by(&:updated_at)&.activate!
      ::LiveMetrics::RefreshCoordinator.sync_user(user.id) if activated.present?
    rescue => e
      ::LiveMetrics::SafeLog.warn("active_provider_check_failed", error: e, user_id: user&.id)
    end

    def activate_fallback_account_for_user!(user)
      return if user.blank? || !provider_accounts_table_ready?

      fallback = ::LiveMetrics::ProviderAccount
        .where(user_id: user.id, provider: ::LiveMetrics.enabled_provider_names)
        .order(updated_at: :desc)
        .detect(&:connected?)
      fallback&.activate!
    rescue => e
      ::LiveMetrics::SafeLog.warn("fallback_provider_activation_failed", error: e, user_id: user&.id)
    end

    def account_payload(
      account,
      include_user:,
      include_live:,
      include_statistics:,
      surface:,
      live_override: LIVE_PAYLOAD_UNSET,
      activity_override: LIVE_PAYLOAD_UNSET
    )
      live =
        if include_live
          live_override.equal?(LIVE_PAYLOAD_UNSET) ? live_payload(account) : live_override
        end
      payload = {
        provider: account.provider,
        provider_label: provider_label(account.provider),
        display_name: account.display_name.presence || default_display_name(account.provider),
        connected: account.connected?,
        active: account.active?,
        visibility: ::LiveMetrics::Permissions.effective_visibility_id(account),
        show_on_profile: account.show_on_profile,
        show_on_user_card: account.show_on_user_card,
        show_in_directory: account.show_in_directory,
        live: live,
        status_label: status_label(live),
        activity: activity_for_payload(account, live, surface, activity_override),
        profile: public_profile_payload(account)
      }

      if surface == :self
        payload[:show_on_streamer_card] = account.show_on_streamer_card
        payload[:audience] = {
          specific_users: audience_users_payload(account.specific_user_ids),
          blocked_users: audience_users_payload(account.blocked_user_ids, exclude_staff: true),
          max_users_per_list: ::LiveMetrics::ProviderAccount::MAX_AUDIENCE_USERS,
        }
        payload[:owner_status] = owner_status_payload(account, live)
      end

      payload[:user] = user_payload(account.user) if include_user

      payload
    end

    def activity_for_payload(account, live, surface, override)
      return nil unless ::LiveMetrics::Activity.enabled?
      if surface == :self
        return ::LiveMetrics::Activity.current_for(current_user)&.public_payload
      end
      return nil unless live&.dig(:status) == "live" && live[:heart_rate].to_i.positive?

      return override unless override.equal?(LIVE_PAYLOAD_UNSET)

      ::LiveMetrics::Activity.active_for_users([account.user_id])[account.user_id]
    end

    def owner_status_payload(account, live)
      return nil unless account.pulsoid?

      code = account.last_error.to_s
      code = "no_data" if code.blank? && live&.dig(:status).to_s == "no_data"
      code = "provider_unavailable" if code.blank? && live&.dig(:status).to_s == "unavailable"
      return nil if code.blank?

      message =
        case code
        when "subscription_required"
          "Pulsoid subscription required. Check your Pulsoid plan."
        when "scope_required"
          "Pulsoid permission is incomplete. Reconnect your account."
        when "reconnect_required", "unauthorized"
          "Pulsoid authorization expired. Reconnect your account."
        when "reconnecting"
          "#{provider_label(account.provider)} is reconnecting."
        when "no_data"
          "No heart-rate signal from #{provider_label(account.provider)}."
        when "provider_unavailable"
          "#{provider_label(account.provider)} is temporarily unavailable."
        else
          nil
        end
      return nil if message.blank?

      { code: code, message: message }
    end

    def live_payload(account)
      if async_current_readings?
        return decorate_async_live_payload(
          account,
          ::LiveMetrics::CurrentStateStore.read(account),
        )
      end

      legacy_live_payload(account)
    end

    def live_payloads_for(accounts)
      accounts = Array(accounts).compact.uniq { |account| account.id }
      return {} if accounts.blank?

      if async_current_readings?
        states = ::LiveMetrics::CurrentStateStore.read_many(accounts)
        return accounts.each_with_object({}) do |account, result|
          result[account.id] = decorate_async_live_payload(account, states[account.id])
        end
      end

      accounts.index_with { |account| legacy_live_payload(account) }
    end

    def legacy_live_payload(account)
      case account.provider
      when ::LiveMetrics::ProviderAccount::PROVIDER_PULSOID
        ::LiveMetrics::PulsoidClient.latest(account)
      when ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE
        ::LiveMetrics::HypeRateClient.latest(account)
      else
        { status: "unavailable", heart_rate: nil, measured_at: nil, measured_at_ms: nil }
      end
    end

    def decorate_async_live_payload(account, state)
      live =
        if state.present?
          state.dup
        else
          {
            status: "no_data",
            heart_rate: nil,
            measured_at: nil,
            measured_at_ms: nil,
            age_seconds: nil,
            error_code: "no_data",
          }
        end

      error = async_live_error(account.provider, live[:status])
      live[:error] = error if error.present?
      live
    end

    def async_live_error(provider, status)
      case status.to_s
      when "unauthorized"
        provider.to_s == ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE ?
          "HypeRate rejected the connection. Check the API key and device ID." :
          "Pulsoid authorization has expired. Reconnect your Pulsoid account."
      when "unavailable"
        "#{provider_label(provider)} data is temporarily unavailable."
      end
    end

    def async_current_readings?
      ::LiveMetrics::RefreshCoordinator.async_enabled?
    end

    def user_payload(user)
      {
        id: user.id,
        username: user.username,
        name: user.name,
        avatar_template: user.avatar_template,
        profile_url: "/u/#{user.username}",
        profile_details: public_user_profile_details(user)
      }
    end

    PROFILE_DETAIL_ALIASES = {
      "age" => %w[age leeftijd birthdate birthday dateofbirth geboortedatum],
      "gender" => %w[gender geslacht]
    }.freeze

    PROFILE_DETAIL_LABELS = {
      "age" => "Age",
      "gender" => "Gender"
    }.freeze

    def public_user_profile_details(user)
      return [] if user.blank? || !defined?(::UserField)

      fields_by_key = profile_detail_user_fields
      return [] if fields_by_key.blank?

      custom_fields = user.custom_fields || {}
      fields_by_key.filter_map do |key, field|
        raw_value = custom_fields["user_field_#{field.id}"]
        next if raw_value.blank?

        value = public_profile_detail_value(key, raw_value)
        next if value.blank?

        { key: key, label: PROFILE_DETAIL_LABELS[key] || field.name.to_s, value: value }
      end
    rescue => e
      ::LiveMetrics::SafeLog.warn("public_profile_detail_lookup_failed", error: e, user_id: user&.id)
      []
    end

    def profile_detail_user_fields
      @profile_detail_user_fields ||= begin
        fields = ::UserField.all.to_a
        fields.each_with_object({}) do |field, memo|
          next unless public_profile_detail_field?(field)

          key = normalized_profile_detail_key(field.name)
          next if key.blank? || memo.key?(key)

          memo[key] = field
        end.sort_by { |key, _| PROFILE_DETAIL_LABELS.keys.index(key) || 99 }.to_h
      end
    rescue => e
      ::LiveMetrics::SafeLog.warn("profile_detail_field_lookup_failed", error: e)
      {}
    end

    def public_profile_detail_field?(field)
      visible_on_card =
        (field.respond_to?(:show_on_user_card) && field.show_on_user_card) ||
        (field.respond_to?(:show_on_user_card?) && field.show_on_user_card?)
      visible_on_profile =
        (field.respond_to?(:show_on_profile) && field.show_on_profile) ||
        (field.respond_to?(:show_on_profile?) && field.show_on_profile?)

      visible_on_card || visible_on_profile
    end

    def normalized_profile_detail_key(name)
      normalized = name.to_s.downcase.gsub(/[^a-z0-9]+/, " ").strip
      compact = normalized.gsub(/\s+/, "")

      PROFILE_DETAIL_ALIASES.find do |_, aliases|
        aliases.any? { |profile_alias| profile_alias == compact || profile_alias == normalized }
      end&.first
    end

    def public_profile_detail_value(key, raw_value)
      value = raw_value.to_s.strip
      return nil if value.blank?

      case key.to_s
      when "age"
        public_age_value(value)
      when "gender"
        value
      else
        nil
      end
    end

    def public_age_value(value)
      return value if value.match?(/\A\d{1,3}\z/)
      return nil unless value.match?(/\d{4}/)

      parsed_date = Date.parse(value)
      today = Date.current
      age = today.year - parsed_date.year
      age -= 1 if today < parsed_date.change(year: today.year)

      age.between?(0, 120) ? age.to_s : nil
    rescue ArgumentError, TypeError
      nil
    end

    def public_profile_payload(account)
      profile = account.profile_hash
      payload = {
        channel: profile["channel"],
        heart_rate_available: profile["heart_rate"] == true
      }
      payload[:device_id_last4] = profile["device_id_last4"] if account.hyperate?
      payload
    end

    def apply_account_settings!(account)
      visibility = params[:visibility].to_s
      if visibility.present?
        allowed_visibility_ids = ::LiveMetrics::Permissions.visibility_option_ids
        unless ::LiveMetrics::ProviderAccount::VISIBILITIES.include?(visibility) && allowed_visibility_ids.include?(visibility)
          return live_metrics_render_error("invalid_visibility", status: 422, message: "Choose an available visibility option.")
        end

        account.visibility = visibility
      end

      account.show_on_profile = boolean_param(:show_on_profile, default: account.show_on_profile)
      account.show_on_user_card = boolean_param(:show_on_user_card, default: account.show_on_user_card)
      account.show_on_streamer_card = boolean_param(:show_on_streamer_card, default: account.show_on_streamer_card)
      account.show_in_directory = boolean_param(:show_in_directory, default: account.show_in_directory)
      account.save!
    rescue ActiveRecord::RecordInvalid => e
      live_metrics_render_error("settings_save_failed", status: 422, message: e.record.errors.full_messages.join(", ").presence || "Your heartrate settings could not be saved.")
    rescue => e
      ::LiveMetrics::SafeLog.warn("account_settings_save_failed", error: e, account_id: account&.id)
      live_metrics_render_error("settings_save_failed", status: 422, message: "Your heartrate settings could not be saved.")
    end

    def visible_live_directory_entries(current_state_only: false)
      limit = SiteSetting.live_metrics_directory_limit.to_i
      return [] if limit <= 0

      # Apply the display limit to actually visible, live entries, not to
      # connected accounts. An older account must not disappear merely because
      # many newer accounts are currently inactive or hidden from this viewer.
      candidates = ::LiveMetrics::ProviderAccount
        .enabled_providers
        .active
        .directory_enabled
        .includes(user: :groups)
        .order(updated_at: :desc, id: :desc)

      entries = []
      offset = 0
      batch_size = [limit, 100].min

      loop do
        batch = candidates.limit(batch_size).offset(offset).to_a
        break if batch.empty?

        offset += batch.length
        visible_accounts = batch.select { |account| can_view_account?(account, surface: :directory) }
        live_by_account_id =
          if current_state_only
            current_state_live_payloads_for(visible_accounts)
          else
            live_payloads_for(visible_accounts)
          end

        visible_accounts.each do |account|
          live = live_by_account_id[account.id]
          next unless directory_live_payload?(live)

          entries << [account, live]
          return entries if entries.length >= limit
        end

        break if batch.length < batch_size
      end

      entries
    end

    def current_state_live_payloads_for(accounts)
      accounts = Array(accounts).compact.uniq { |account| account.id }
      return {} if accounts.blank?

      states = ::LiveMetrics::CurrentStateStore.read_many(accounts)
      accounts.each_with_object({}) do |account, result|
        result[account.id] = decorate_async_live_payload(account, states[account.id])
      end
    end

    def can_view_account?(account, surface:)
      return false unless account&.connected?
      return false unless account.active?
      return false unless ::LiveMetrics.enabled_provider_names.include?(account.provider)

      case surface
      when :directory
        return false unless account.show_in_directory
      when :profile
        return false unless account.show_on_profile
      when :user_card
        return false unless account.show_on_user_card
      when :streamer_card
        return false unless SiteSetting.live_metrics_show_on_streamer_cards && account.show_on_streamer_card
      end

      ::LiveMetrics::Permissions.can_view_account?(account, current_user)
    end

    def normalized_usernames_param(key)
      raw_values = params[key]
      values = raw_values.is_a?(Array) ? raw_values : [raw_values]

      values
        .compact
        .flat_map { |value| value.to_s.split(/[|,\n]/) }
        .map { |value| value.to_s.strip.downcase }
        .reject(&:blank?)
        .uniq
        .first(USER_CARD_BATCH_LIMIT)
    end

    def append_user_card_readings!(
      rows,
      usernames,
      users_by_username,
      accounts_by_user_id,
      live_by_account_id,
      activities_by_user_id,
      surface,
      expires_at_ms: nil
    )
      usernames.each do |username_lower|
        user = users_by_username[username_lower]
        next if user.blank?

        account = accounts_by_user_id[user.id]
        next unless can_view_account?(account, surface: surface)

        live = live_by_account_id[account.id]
        next unless directory_live_payload?(live)
        next unless live[:heart_rate].to_i.positive?

        reading = user_card_live_payload(user, live, surface, activities_by_user_id[user.id])
        if expires_at_ms
          # Do not let a cached BPM outlive the last confirmed live stream.
          next unless reading[:expires_at_ms].to_i.positive?
          reading[:expires_at_ms] = [reading[:expires_at_ms].to_i, expires_at_ms.to_i].min
          next if reading[:expires_at_ms] <= (Time.now.to_f * 1000).to_i
        end
        rows << reading
      end
    end

    def user_card_live_payload(user, live, surface, activity = nil)
      measured_at_ms = live[:measured_at_ms].to_i
      if measured_at_ms <= 0 && live[:measured_at].present?
        parsed_measured_at = Time.zone.parse(live[:measured_at].to_s)
        measured_at_ms = (parsed_measured_at.to_f * 1000).to_i if parsed_measured_at
      end
      if measured_at_ms <= 0 && live[:age_seconds].present?
        measured_at_ms = ((Time.zone.now.to_f - live[:age_seconds].to_i) * 1000).to_i
      end

      expires_at_ms =
        if measured_at_ms.positive?
          measured_at_ms + (SiteSetting.live_metrics_live_threshold_seconds.to_i * 1000)
        end

      {
        username: user.username_lower,
        surface: surface.to_s,
        heart_rate: live[:heart_rate].to_i,
        measured_at: live[:measured_at],
        measured_at_ms: measured_at_ms.positive? ? measured_at_ms : nil,
        age_seconds: live[:age_seconds],
        expires_at_ms: expires_at_ms,
        activity: activity,
      }
    rescue ArgumentError, TypeError, NoMethodError
      {
        username: user.username_lower,
        surface: surface.to_s,
        heart_rate: live[:heart_rate].to_i,
        measured_at: live[:measured_at],
        measured_at_ms: live[:measured_at_ms],
        age_seconds: live[:age_seconds],
        expires_at_ms: nil,
        activity: activity,
      }
    end

    def visibility_options
      ::LiveMetrics::Permissions.visibility_option_ids.map do |id|
        { id: id, label: visibility_label(id) }
      end
    end

    def visibility_label(id)
      case id.to_s
      when "private"
        "Only me"
      when "specific_users"
        "Specific users"
      when "logged_in"
        "All members"
      when "public"
        "Public"
      when "staff"
        "Staff only"
      else
        id.to_s.titleize
      end
    end


    def owned_provider_account!
      provider = params[:provider].to_s
      unless ::LiveMetrics.enabled_provider_names.include?(provider)
        live_metrics_render_error("provider_disabled", status: 404, message: "That provider is not available.")
        return nil
      end

      account = ::LiveMetrics::ProviderAccount.find_by(user_id: current_user.id, provider: provider)
      if account.blank? || !account.connected?
        live_metrics_render_error("account_not_found", status: 404, message: "Connect this provider before changing its audience.")
        return nil
      end
      account
    end

    def audience_mode!
      mode = params[:mode].to_s
      return mode if %w[specific blocked].include?(mode)

      live_metrics_render_error("invalid_audience_mode", status: 422, message: "Choose a valid audience list.")
      nil
    end

    def audience_target_user!
      username = params[:username].to_s.strip.downcase
      user = ::User.find_by(username_lower: username, active: true, staged: false)
      if user.blank? || user.id == current_user.id
        live_metrics_render_error("invalid_audience_user", status: 422, message: "Choose another active member.")
        return nil
      end
      user
    end

    def normalized_audience_ids(value)
      ::LiveMetrics::Permissions.audience_ids(value)
    end

    def normalized_blocked_audience_ids(value)
      ids = normalized_audience_ids(value)
      return ids if ids.blank?

      staff_ids = ::User.where(id: ids).where("admin OR moderator").pluck(:id)
      ids - staff_ids
    end

    def audience_users_payload(ids, exclude_staff: false)
      normalized = normalized_audience_ids(ids)
      return [] if normalized.blank?

      users = ::User.where(id: normalized, active: true, staged: false)
      users = users.where(admin: false, moderator: false) if exclude_staff
      users_by_id = users.index_by(&:id)

      normalized.filter_map { |id| users_by_id[id] }.map { |user| audience_user_payload(user) }
    end

    def audience_user_payload(user)
      {
        username: user.username,
        name: user.name,
        avatar_template: user.avatar_template,
      }
    end

    def boolean_param(key, default:)
      return default unless params.key?(key)

      ActiveModel::Type::Boolean.new.cast(params[key])
    end

    def status_label(live)
      case live&.dig(:status).to_s
      when "live"
        "Live"
      when "delayed"
        "Delayed"
      when "stale"
        "No recent signal"
      when "no_data"
        "No heart-rate data yet"
      when "unauthorized"
        "Reconnect required"
      else
        "Unavailable"
      end
    end

    def directory_live_payload?(live)
      live&.dig(:status).to_s == "live" && live&.dig(:heart_rate).present?
    end

    def live_sort_key(live)
      status = live&.dig(:status).to_s
      status_rank = { "live" => 0, "delayed" => 1, "stale" => 2, "no_data" => 3, "unauthorized" => 4, "unavailable" => 5 }[status] || 9
      age = live&.dig(:age_seconds).to_i
      [status_rank, age]
    end

    def provider_label(provider)
      case provider.to_s
      when ::LiveMetrics::ProviderAccount::PROVIDER_PULSOID
        "Pulsoid"
      when ::LiveMetrics::ProviderAccount::PROVIDER_HYPERATE
        "HypeRate"
      else
        provider.to_s.titleize
      end
    end

    def default_display_name(provider)
      "#{provider_label(provider)} account"
    end

    def normalize_provider(provider)
      provider = provider.to_s.downcase.strip
      ::LiveMetrics::ProviderAccount::PROVIDERS.include?(provider) ? provider : nil
    end

    def masked_device_id(device_id)
      value = device_id.to_s
      return "device" if value.blank?
      return "device #{value}" if value.length <= 8

      "device #{value.first(4)}…#{value.last(4)}"
    end

    def database_not_ready_message
      "The Heartrate database table is not ready yet. Run Discourse migrations and rebuild/restart."
    end
  end
end
