import Controller from "@ember/controller";
import { action } from "@ember/object";
import { tracked } from "@glimmer/tracking";
import { ajax } from "discourse/lib/ajax";
import { i18n } from "discourse-i18n";

const PROVIDERS = ["hyperate", "pulsoid"];
const RECONNECT_REASON_KEYS = new Set([
  "none",
  "stream_ended",
  "token_refresh_due",
  "transport_stalled",
  "no_data",
  "transport_error",
  "authorization_failed",
  "subscription_required",
  "scope_required",
  "rate_limited",
  "provider_unavailable",
  "configuration_error",
  "protocol_error",
  "unexpected_error",
  "unknown",
]);
const JOIN_RESULT_KEYS = new Set(["none", "successful"]);

function formatNumber(value) {
  const number = Number(value || 0);
  return Number.isFinite(number) ? new Intl.NumberFormat().format(number) : "0";
}

function formatDateTime(value) {
  if (!value) {
    return i18n("admin.live_metrics.health.not_available");
  }

  const date = new Date(value);
  if (Number.isNaN(date.getTime())) {
    return i18n("admin.live_metrics.health.not_available");
  }

  return new Intl.DateTimeFormat(undefined, {
    dateStyle: "medium",
    timeStyle: "medium",
  }).format(date);
}

function formatAge(value) {
  if (value === null || value === undefined || value === "") {
    return i18n("admin.live_metrics.health.not_available");
  }

  const seconds = Math.max(0, Number(value) || 0);
  if (seconds < 60) {
    return i18n("admin.live_metrics.health.seconds", {
      count: Math.round(seconds),
    });
  }

  const minutes = Math.floor(seconds / 60);
  const remainingSeconds = Math.round(seconds % 60);
  return i18n("admin.live_metrics.health.minutes_seconds", {
    minutes,
    seconds: remainingSeconds,
  });
}

function enabledLabel(value) {
  return value
    ? i18n("admin.live_metrics.health.enabled")
    : i18n("admin.live_metrics.health.disabled");
}

function yesNoLabel(value) {
  return value
    ? i18n("admin.live_metrics.health.yes")
    : i18n("admin.live_metrics.health.no");
}

function severityBadgeClass(severity) {
  switch (String(severity || "ok")) {
    case "critical":
      return "is-critical";
    case "warning":
      return "is-warning";
    case "info":
      return "is-info";
    default:
      return "is-ok";
  }
}

function extractError(error) {
  return (
    error?.jqXHR?.responseJSON?.errors?.[0] ||
    error?.responseJSON?.errors?.[0] ||
    error?.message ||
    i18n("admin.live_metrics.health.load_error")
  );
}

function freshnessSeverity(collector) {
  if (!collector.expected) {
    return "info";
  }
  if (!collector.available) {
    return "critical";
  }
  return Number(collector.age_seconds || 0) >= 5 ? "warning" : "ok";
}

function sessionSeverity(collector) {
  if (
    Number(collector.stalled || 0) > 0 ||
    Number(collector.unauthorized || 0) > 0 ||
    Number(collector.scope_required || 0) > 0
  ) {
    return "critical";
  }
  if (
    Number(collector.reconnecting || 0) > 0 ||
    Number(collector.subscription_required || 0) > 0
  ) {
    return "warning";
  }
  return collector.expected ? "ok" : "info";
}

export default class AdminPluginsLiveMetricsHealthController extends Controller {
  @tracked data = null;
  @tracked isLoading = false;
  @tracked error = null;

  resetState() {
    this.data = null;
    this.isLoading = false;
    this.error = null;
  }

  @action
  async loadHealth() {
    if (this.isLoading) {
      return;
    }

    this.isLoading = true;
    this.error = null;

    try {
      this.data = await ajax("/admin/plugins/live-metrics/health.json");
    } catch (error) {
      this.error = extractError(error);
    } finally {
      this.isLoading = false;
    }
  }

  get hasData() {
    return Boolean(this.data);
  }

  get generatedAtLabel() {
    return formatDateTime(this.data?.generated_at);
  }

  get overallLabel() {
    const state = String(this.data?.overall?.state || "inactive");
    return i18n(`admin.live_metrics.health.overall.${state}.label`);
  }

  get overallDescription() {
    const state = String(this.data?.overall?.state || "inactive");
    return i18n(`admin.live_metrics.health.overall.${state}.description`);
  }

  get overallBadgeClass() {
    return severityBadgeClass(this.data?.overall?.severity);
  }

  get warningItems() {
    return (this.data?.warnings || []).map((warning) => {
      const code = String(warning?.code || "unknown");
      const values = warning?.values || {};
      return {
        code,
        severity: String(warning?.severity || "warning"),
        badgeClass: severityBadgeClass(warning?.severity),
        title: i18n(`admin.live_metrics.health.warnings.${code}.title`, values),
        description: i18n(
          `admin.live_metrics.health.warnings.${code}.description`,
          values
        ),
      };
    });
  }

  get hasWarnings() {
    return this.warningItems.length > 0;
  }

  collectorFor(provider) {
    return (
      this.data?.collectors?.[provider] ||
      (provider === "hyperate" ? this.data?.collector : null) ||
      {}
    );
  }

  providerLabel(provider) {
    return i18n(`admin.live_metrics.health.providers.${provider}`);
  }

  get summaryCards() {
    const accounts = this.data?.accounts || {};
    const providerCards = PROVIDERS.map((provider) => {
      const collector = this.collectorFor(provider);
      return {
        label: i18n("admin.live_metrics.health.cards.provider_collector.label", {
          provider: this.providerLabel(provider),
        }),
        value: collector.expected
          ? collector.available
            ? i18n("admin.live_metrics.health.cards.collector.running")
            : i18n("admin.live_metrics.health.cards.collector.unavailable")
          : i18n("admin.live_metrics.health.cards.collector.inactive"),
        detail: collector.available
          ? i18n("admin.live_metrics.health.cards.collector.updated", {
              age: formatAge(collector.age_seconds),
            })
          : i18n("admin.live_metrics.health.cards.collector.no_health"),
        badgeClass: severityBadgeClass(freshnessSeverity(collector)),
      };
    });

    providerCards.push({
      label: i18n("admin.live_metrics.health.cards.accounts.label"),
      value: accounts.available
        ? formatNumber(accounts.active_total)
        : i18n("admin.live_metrics.health.not_available"),
      detail: accounts.available
        ? i18n("admin.live_metrics.health.cards.accounts.detail", {
            hyperate: formatNumber(accounts.active_hyperate),
            pulsoid: formatNumber(accounts.active_pulsoid),
          })
        : i18n("admin.live_metrics.health.cards.accounts.unavailable"),
      badgeClass: severityBadgeClass(accounts.available ? "ok" : "warning"),
    });

    return providerCards;
  }

  get collectorSections() {
    return PROVIDERS.map((provider) => {
      const collector = this.collectorFor(provider);
      const reconnectReason = RECONNECT_REASON_KEYS.has(
        String(collector.last_reconnect_reason)
      )
        ? String(collector.last_reconnect_reason)
        : "unknown";
      const joinResult = JOIN_RESULT_KEYS.has(String(collector.last_join_result))
        ? String(collector.last_join_result)
        : "none";
      const detailParts = [
        i18n("admin.live_metrics.health.cards.sessions.detail", {
          reconnecting: formatNumber(collector.reconnecting),
          stalled: formatNumber(collector.stalled),
          unauthorized: formatNumber(collector.unauthorized),
        }),
      ];
      if (provider === "pulsoid") {
        detailParts.push(
          i18n("admin.live_metrics.health.cards.sessions.pulsoid_detail", {
            subscription: formatNumber(collector.subscription_required),
            scope: formatNumber(collector.scope_required),
          })
        );
      }

      return {
        provider,
        title: i18n("admin.live_metrics.health.collector_section.title", {
          provider: this.providerLabel(provider),
        }),
        description: i18n(
          "admin.live_metrics.health.collector_section.description",
          { provider: this.providerLabel(provider) }
        ),
        summaryCards: [
          {
            label: i18n("admin.live_metrics.health.cards.sessions.label"),
            value: i18n("admin.live_metrics.health.cards.sessions.value", {
              connected: formatNumber(collector.connected),
              sessions: formatNumber(collector.sessions),
            }),
            detail: detailParts.join(" · "),
            badgeClass: severityBadgeClass(sessionSeverity(collector)),
          },
          {
            label: i18n("admin.live_metrics.health.cards.capacity.label"),
            value:
              Number(collector.limit || 0) > 0
                ? `${formatNumber(collector.sessions)} / ${formatNumber(
                    collector.limit
                  )}`
                : "—",
            detail: collector.limit_reached
              ? i18n("admin.live_metrics.health.cards.capacity.reached")
              : i18n("admin.live_metrics.health.cards.capacity.available"),
            badgeClass: severityBadgeClass(
              collector.limit_reached
                ? "warning"
                : collector.expected
                  ? "ok"
                  : "info"
            ),
          },
        ],
        activityCards: [
          {
            label: i18n("admin.live_metrics.health.activity.frames"),
            value: formatNumber(collector.frames),
          },
          {
            label: i18n("admin.live_metrics.health.activity.readings"),
            value: formatNumber(collector.readings),
          },
          {
            label: i18n("admin.live_metrics.health.activity.reconnects"),
            value: formatNumber(collector.reconnects),
          },
          {
            label:
              provider === "pulsoid"
                ? i18n("admin.live_metrics.health.activity.authorization_failures")
                : i18n("admin.live_metrics.health.activity.stalls"),
            value: formatNumber(
              provider === "pulsoid"
                ? collector.authorization_failures
                : collector.stalls
            ),
          },
        ],
        operationalRows: [
          {
            label: i18n("admin.live_metrics.health.operational.health_version"),
            value: collector.version
              ? `v${formatNumber(collector.version)}`
              : i18n("admin.live_metrics.health.not_available"),
            detail: i18n(
              "admin.live_metrics.health.operational.health_version_detail"
            ),
          },
          {
            label: i18n("admin.live_metrics.health.operational.last_join_result"),
            value: i18n(`admin.live_metrics.health.join_results.${joinResult}`),
            detail: formatDateTime(collector.last_successful_join_at),
          },
          {
            label: i18n(
              "admin.live_metrics.health.operational.last_reconnect_reason"
            ),
            value: i18n(
              `admin.live_metrics.health.reconnect_reasons.${reconnectReason}`
            ),
            detail: formatDateTime(collector.last_reconnect_at),
          },
          {
            label: i18n("admin.live_metrics.health.operational.oldest_frame"),
            value: formatAge(collector.oldest_frame_age_seconds),
            detail: i18n(
              "admin.live_metrics.health.operational.oldest_frame_detail"
            ),
          },
          {
            label: i18n("admin.live_metrics.health.operational.oldest_event"),
            value: formatAge(collector.oldest_event_age_seconds),
            detail: i18n(
              "admin.live_metrics.health.operational.oldest_event_detail"
            ),
          },
          {
            label: i18n(
              "admin.live_metrics.health.operational.collector_started"
            ),
            value: formatDateTime(collector.collector_started_at),
            detail: i18n(
              "admin.live_metrics.health.operational.collector_started_detail"
            ),
          },
        ],
      };
    });
  }

  collectorRowsFor(provider) {
    const section = this.collectorSections.find((item) => item.provider === provider);
    if (!section) {
      return [];
    }
    return [
      ...section.summaryCards.map((card) => ({ label: card.label, value: card.value, detail: card.detail })),
      ...section.activityCards.map((card) => ({ label: card.label, value: card.value, detail: "" })),
      ...section.operationalRows,
    ];
  }

  get hyperateTitle() {
    return i18n("admin.live_metrics.health.collector_section.title", {
      provider: this.providerLabel("hyperate"),
    });
  }

  get hyperateDescription() {
    return i18n("admin.live_metrics.health.collector_section.description", {
      provider: this.providerLabel("hyperate"),
    });
  }

  get pulsoidTitle() {
    return i18n("admin.live_metrics.health.collector_section.title", {
      provider: this.providerLabel("pulsoid"),
    });
  }

  get pulsoidDescription() {
    return i18n("admin.live_metrics.health.collector_section.description", {
      provider: this.providerLabel("pulsoid"),
    });
  }

  get hyperateRows() {
    return this.collectorRowsFor("hyperate");
  }

  get pulsoidRows() {
    return this.collectorRowsFor("pulsoid");
  }

  // Flat cards intentionally avoid nested dynamic template collections. Each
  // provider/endpoint has independent, privacy-safe counters per time window.
  get telemetryRows() {
    const keys = ["last_15m", "last_1h", "last_24h"];
    const endpoints = ["directory", "badge_status", "live_preview", "user_cards"];
    const rows = [];

    for (const key of keys) {
      const window = this.data?.diagnostics?.[key];
      const period = i18n(`admin.live_metrics.health.telemetry.periods.${key}`);
      if (!window?.available) {
        rows.push({
          label: period,
          value: i18n("admin.live_metrics.health.not_available"),
          detail: i18n("admin.live_metrics.health.telemetry.no_data"),
        });
        continue;
      }

      for (const provider of PROVIDERS) {
        const data = window.providers?.[provider] || {};
        const reasons = data.reconnects || {};
        const total = Object.values(reasons).reduce((sum, count) => sum + Number(count || 0), 0);
        const breakdown = Object.entries(reasons)
          .filter(([reason, count]) => Number(count) > 0 && RECONNECT_REASON_KEYS.has(reason))
          .map(([reason, count]) => `${i18n(`admin.live_metrics.health.reconnect_reasons.${reason}`)}: ${formatNumber(count)}`);
        const phases = Object.entries(data.transport_phases || {})
          .filter(([, count]) => Number(count) > 0)
          .map(([phase, count]) => `${phase}: ${formatNumber(count)}`);
        const recovery = data.recovery_count
          ? i18n("admin.live_metrics.health.telemetry.recoveries", {
              count: formatNumber(data.recovery_count),
              average: formatNumber(data.average_recovery_ms),
            })
          : i18n("admin.live_metrics.health.telemetry.no_recoveries");
        rows.push({
          label: `${period} · ${this.providerLabel(provider)}`,
          value: i18n("admin.live_metrics.health.telemetry.reconnect_total", { count: formatNumber(total) }),
          detail: [...breakdown, ...phases, recovery].join(" · ") || recovery,
        });
      }

      for (const endpoint of endpoints) {
        const data = window.api?.[endpoint] || {};
        rows.push({
          label: `${period} · ${i18n(`admin.live_metrics.health.telemetry.endpoints.${endpoint}`)}`,
          value: i18n("admin.live_metrics.health.telemetry.requests", { count: formatNumber(data.requests) }),
          detail: i18n("admin.live_metrics.health.telemetry.api_detail", {
            rate_limit: formatNumber(data.http_429),
            errors: formatNumber(data.http_5xx),
            latency: data.average_ms === null || data.average_ms === undefined
              ? "—"
              : formatNumber(data.average_ms),
          }),
        });
      }
    }
    return rows;
  }

  get recentOperationalEvents() {
    return (this.data?.recent_operational_events || []).map((event) => {
      const reason = RECONNECT_REASON_KEYS.has(String(event.reason)) ? event.reason : "unknown";
      return {
        label: `${formatDateTime(event.occurred_at)} · ${this.providerLabel(event.provider === "pulsoid" ? "pulsoid" : "hyperate")}`,
        value: i18n(`admin.live_metrics.health.reconnect_reasons.${reason}`),
        detail: i18n("admin.live_metrics.health.telemetry.event_note"),
      };
    });
  }

  get directoryDiagnostic() {
    const directory = this.data?.directory || {};
    return {
      label: i18n("admin.live_metrics.health.telemetry.directory_limit"),
      value: formatNumber(directory.limit),
      detail: directory.eligible_accounts === null || directory.eligible_accounts === undefined
        ? i18n("admin.live_metrics.health.not_available")
        : i18n("admin.live_metrics.health.telemetry.directory_candidates", {
            count: formatNumber(directory.eligible_accounts),
          }),
    };
  }

  get configurationRows() {
    const configuration = this.data?.configuration || {};
    return [
      {
        label: i18n("admin.live_metrics.health.configuration.plugin_enabled"),
        value: enabledLabel(configuration.plugin_enabled),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.async_enabled"),
        value: enabledLabel(configuration.async_current_readings_enabled),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.hyperate_enabled"),
        value: enabledLabel(configuration.hyperate_enabled),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.hyperate_streaming_enabled"
        ),
        value: enabledLabel(configuration.hyperate_streaming_setting_enabled),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.hyperate_streaming_operational"
        ),
        value: enabledLabel(configuration.hyperate_streaming_operational),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.hyperate_client_configured"
        ),
        value: yesNoLabel(configuration.hyperate_client_configured),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.hyperate_max_streams"),
        value: formatNumber(configuration.hyperate_max_streams),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.hyperate_timeout"),
        value: formatAge(configuration.hyperate_stream_stall_timeout_seconds),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.pulsoid_enabled"),
        value: enabledLabel(configuration.pulsoid_enabled),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.pulsoid_streaming_enabled"
        ),
        value: enabledLabel(configuration.pulsoid_streaming_setting_enabled),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.pulsoid_streaming_operational"
        ),
        value: enabledLabel(configuration.pulsoid_streaming_operational),
      },
      {
        label: i18n(
          "admin.live_metrics.health.configuration.pulsoid_client_configured"
        ),
        value: yesNoLabel(configuration.pulsoid_client_configured),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.pulsoid_max_streams"),
        value: formatNumber(configuration.pulsoid_max_streams),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.pulsoid_timeout"),
        value: formatAge(
          configuration.pulsoid_stream_transport_timeout_seconds
        ),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.frontend_poll"),
        value: formatAge(configuration.frontend_poll_interval_seconds),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.provider_refresh"),
        value: formatAge(configuration.provider_refresh_interval_seconds),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.live_threshold"),
        value: formatAge(configuration.live_threshold_seconds),
      },
      {
        label: i18n("admin.live_metrics.health.configuration.stale_threshold"),
        value: formatAge(configuration.stale_threshold_seconds),
      },
    ];
  }

  get privacyRows() {
    const storage = this.data?.storage || {};
    return [
      {
        label: i18n("admin.live_metrics.health.privacy.current_state"),
        value: i18n("admin.live_metrics.health.privacy.latest_only_redis"),
        detail: i18n("admin.live_metrics.health.privacy.current_state_detail", {
          seconds: formatNumber(storage.current_state_ttl_seconds),
        }),
      },
      {
        label: i18n("admin.live_metrics.health.privacy.history"),
        value: storage.historical_reading_storage
          ? i18n("admin.live_metrics.health.yes")
          : i18n("admin.live_metrics.health.no"),
        detail: i18n("admin.live_metrics.health.privacy.history_detail"),
      },
      {
        label: i18n("admin.live_metrics.health.privacy.health_payload"),
        value: i18n("admin.live_metrics.health.privacy.aggregate_only"),
        detail: i18n("admin.live_metrics.health.privacy.health_payload_detail"),
      },
    ];
  }
}
