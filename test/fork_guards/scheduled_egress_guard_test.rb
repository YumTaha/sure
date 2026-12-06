require "test_helper"

# Fork guard: no scheduled job may reach the network on its own.
#
# Production stores an OpenAI access token in Settings with every user's AI
# switched off, so today nothing is sent. That makes the per-user AI check the
# only thing between this family's transactions and OpenAI. If an upstream
# merge ever schedules an AI job without that check -- or adds a new job that
# calls out at all -- the stored credential starts transmitting with no change
# on our side and no conflict in the merge. Same shape as upstream #4141's logo
# lookups. Standing rule: this instance transmits nothing to anyone.
#
# Every scheduled job runs here with the network blocked, in the production AI
# state: the entries in config/schedule.yml AND the jobs that CronScheduler
# subclasses register at boot (sync_all_accounts, import_market_data), which
# never appear in that file. A job not on the list below fails the build the
# moment it makes a request, so a NEW scheduled job is guilty until reviewed,
# whichever way it is scheduled.
class ScheduledEgressGuardTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  # Scheduled jobs that may reach the network, and why that is acceptable.
  # Not executed here. Adding to this list needs a reason that holds for
  # THIS deployment, not upstream's.
  REVIEWED_NETWORK_JOBS = {
    # Gated on managed mode or Setting.demo_family_refresh_enabled; production
    # is self-hosted with the setting false, so it returns immediately there.
    "refresh_demo_family" => "DemoFamilyRefreshJob",
    # Probes the configured market-data provider with fixed public tickers
    # (MSFT, AAPL); sends nothing about this family.
    "run_security_health_checks" => "SecurityHealthCheckJob",
    # The app's purpose: syncs every connected account with its provider
    # (Plaid here). Registered by AutoSyncScheduler, not schedule.yml.
    "sync_all_accounts" => "SyncAllJob",
    # Daily prices and exchange rates from the configured market-data provider
    # (Twelve Data here) for the securities and currencies the family holds.
    # Registered by MarketDataScheduler, not schedule.yml.
    "import_market_data" => "ImportMarketDataJob"
  }.freeze

  setup do
    Setting.llm_provider = "openai"
    Setting.openai_access_token = "sk-guard-not-a-real-token"
    Setting.openai_uri_base = nil
    User.update_all(ai_enabled: false)
  end

  test "no scheduled job reaches the network in the production AI state" do
    attempts = Hash.new { |h, k| h[k] = [] }
    current = nil
    WebMock.reset!
    WebMock.disable_net_connect!
    stub_request(:any, /.*/).to_return do |request|
      attempts[current] << "#{request.method.upcase} #{request.uri.host}"
      { status: 599, body: "" }
    end

    jobs = scheduled_jobs
    assert_operator jobs.size, :>=, 17, "found only #{jobs.size} scheduled jobs -- the guard would be vacuous"

    jobs.each do |name, cfg|
      next if REVIEWED_NETWORK_JOBS.key?(name)

      current = name
      begin
        perform_enqueued_jobs { cfg["class"].constantize.perform_now(*Array(cfg["args"])) }
      rescue StandardError
        # A job that errors here is not this guard's concern; one that reaches
        # the network before erroring is, and is recorded above.
      end
    end

    offenders = attempts.transform_values(&:uniq).reject { |_, hosts| hosts.empty? }
    assert_empty offenders,
      "Scheduled job(s) reached the network with every user's AI switched off: #{offenders.inspect}. " \
      "Production stores an OpenAI token, so an ungated AI job sends this family's data out. Gate it on the " \
      "user's AI opt-in, or -- only if it sends nothing about the family -- add it to REVIEWED_NETWORK_JOBS with a reason."
  end

  test "the reviewed exceptions still exist under the same class" do
    jobs = scheduled_jobs
    REVIEWED_NETWORK_JOBS.each do |name, klass|
      next unless jobs.key?(name)

      assert_equal klass, jobs[name]["class"],
        "#{name} now runs #{jobs[name]["class"]}, not the #{klass} that was reviewed. Re-review it before allowing it to call out."
    end
  end

  test "jobs registered by CronScheduler subclasses are found, not skipped" do
    dynamic = dynamic_jobs
    assert_includes dynamic.keys, "sync_all_accounts",
      "AutoSyncScheduler's job was not discovered, so jobs scheduled outside config/schedule.yml are invisible to this guard."
    assert_includes dynamic.keys, "import_market_data",
      "MarketDataScheduler's job was not discovered, so jobs scheduled outside config/schedule.yml are invisible to this guard."
  end

  private
    # name => { "class" => ..., "args" => ... }, from both sources the app schedules with.
    def scheduled_jobs
      schedule = YAML.load_file(Rails.root.join("config/schedule.yml"), aliases: true)
      from_file = schedule.select { |_, cfg| cfg.is_a?(Hash) && cfg["class"] }
      from_file.merge(dynamic_jobs)
    end

    # CronScheduler subclasses register their job at boot via Sidekiq::Cron, so
    # it never appears in config/schedule.yml. Ask each one for the attributes
    # it would register, the same call its upsert uses.
    def dynamic_jobs
      Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/services"))
      CronScheduler.descendants.to_h do |scheduler|
        attributes = scheduler.send(:job_attributes, "0 0 * * *")
        [ attributes[:name].to_s, { "class" => attributes[:class].to_s, "args" => attributes[:args] } ]
      end
    end
end
