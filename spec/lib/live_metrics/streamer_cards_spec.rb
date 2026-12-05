# frozen_string_literal: true

RSpec.describe LiveMetrics::StreamerCards do
  fab!(:viewer) { Fabricate(:user) }

  let(:stream_status) do
    Class.new do
      def self.live_user_snapshot; end
    end
  end
  let(:snapshot) do
    { user_ids: [viewer.id], expires_at_ms: (Time.now.to_f * 1000).to_i + 15_000 }
  end

  before do
    SiteSetting.live_metrics_show_on_streamer_cards = true
    SiteSetting.stubs(:streamers_enabled).returns(true)
    SiteSetting.stubs(:streamers_streams_page_requires_login).returns(true)
    stub_const("Streamers::LiveStatus", stream_status)
    stream_status.stubs(:live_user_snapshot).returns(snapshot)
  end

  it "returns a fresh stream snapshot to a logged-in viewer" do
    expect(described_class.live_snapshot(viewer)).to eq(snapshot)
  end

  it "respects the Streamers page login requirement" do
    expect(described_class.live_snapshot(nil)).to be_nil
    SiteSetting.stubs(:streamers_streams_page_requires_login).returns(false)
    expect(described_class.live_snapshot(nil)).to eq(snapshot)
  end

  it "fails closed when the global switch or Streamers is disabled" do
    SiteSetting.live_metrics_show_on_streamer_cards = false
    expect(described_class.live_snapshot(viewer)).to be_nil
    SiteSetting.live_metrics_show_on_streamer_cards = true
    SiteSetting.stubs(:streamers_enabled).returns(false)
    expect(described_class.live_snapshot(viewer)).to be_nil
  end

  it "fails closed when the optional Streamers integration is absent" do
    hide_const("Streamers::LiveStatus")
    expect(described_class.live_snapshot(viewer)).to be_nil
  end

  it "fails closed on an expired, missing, or unreadable snapshot" do
    stream_status.stubs(:live_user_snapshot).returns(snapshot.merge(expires_at_ms: 1))
    expect(described_class.live_snapshot(viewer)).to be_nil
    stream_status.stubs(:live_user_snapshot).returns(nil)
    expect(described_class.live_snapshot(viewer)).to be_nil
    stream_status.stubs(:live_user_snapshot).raises(StandardError)
    expect(described_class.live_snapshot(viewer)).to be_nil
  end
end
