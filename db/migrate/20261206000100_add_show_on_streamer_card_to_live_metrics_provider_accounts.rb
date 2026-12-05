# frozen_string_literal: true

class AddShowOnStreamerCardToLiveMetricsProviderAccounts < ActiveRecord::Migration[7.0]
  def change
    add_column :live_metrics_provider_accounts, :show_on_streamer_card, :boolean, null: false, default: true
  end
end
