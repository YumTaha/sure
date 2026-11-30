require "test_helper"

# PRIVACY GUARD -- this fork sends telemetry to nobody.
#
# This instance is a self-hosted personal-finance app on a private tailnet. The
# owner's standing rule (2026-10-09) is that no analytics, tracing or usage data
# leaves the box, ever. These tests are the tripwire that keeps an upstream sync
# from quietly changing that: they fail the build when a new egress path appears
# or an existing one stops being gated the way our deployment assumes.
#
# They deliberately assert on SOURCE and CONFIG rather than runtime, because in
# the test environment every client below is inert anyway -- which is exactly
# why a runtime-only check would prove nothing.
class PrivacyGuardTest < ActiveSupport::TestCase
  # For the logo-job guards below: asserts nothing gets enqueued.
  include ActiveJob::TestHelper

  # Every known outbound telemetry/observability integration, and the ENV knob
  # that must gate it. Adding an entry here is a deliberate, reviewed act.
  #
  # posthog is the dangerous one: upstream defaults POSTHOG_FEEDBACK_ENABLED to
  # "true" in production, so production MUST set it false (we do, in both
  # ~/docker-apps/sure/.env and the x-rails-env anchor of compose.yml).
  # The 00_ prefix makes it load before content_security_policy.rb, which
  # reads its config. The client also needs an https POSTHOG_HOST.
  POSTHOG_INITIALIZER = "00_posthog.rb"

  KNOWN_TELEMETRY = {
    "posthog-ruby"  => { initializer: POSTHOG_INITIALIZER, env: %w[POSTHOG_KEY POSTHOG_FEEDBACK_ENABLED] },
    # Upstream moved the Gemfile entry to posthog-rails (2026-11, pulls
    # posthog-ruby in). Only safe while it stays `require: false`: its railtie
    # would otherwise auto-capture exceptions. Enforced by a test below.
    "posthog-rails" => { initializer: POSTHOG_INITIALIZER, env: %w[POSTHOG_KEY POSTHOG_FEEDBACK_ENABLED] },
    "sentry-ruby"   => { initializer: "sentry.rb",   env: %w[SENTRY_DSN] },
    "sentry-rails"  => { initializer: "sentry.rb",   env: %w[SENTRY_DSN] },
    "sentry-sidekiq" => { initializer: "sentry.rb",  env: %w[SENTRY_DSN] },
    "skylight"      => { initializer: nil,           env: %w[SKYLIGHT_AUTHENTICATION] },
    # Upstream replaced langfuse-ruby with OpenTelemetry as the transport for
    # the SAME Langfuse integration (2026-10-26). These seven gems are pulled in
    # by lib/langfuse_tracing.rb and are constructed ONLY inside the
    # LANGFUSE_PUBLIC_KEY + LANGFUSE_SECRET_KEY guard in langfuse.rb -- there is
    # no global OpenTelemetry::SDK.configure and no auto-instrumentation, which
    # the test below enforces. Reviewed and allowlisted deliberately.
    "langfuse-ruby"                      => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-api"                  => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-common"               => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-exporter-otlp"        => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-exporter-otlp-common" => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-registry"             => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-sdk"                  => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    "opentelemetry-semantic_conventions" => { initializer: "langfuse.rb", env: %w[LANGFUSE_PUBLIC_KEY LANGFUSE_SECRET_KEY] },
    # Logtail (Better Stack) log shipping, added upstream 2026-10-26. Gated in
    # config/environments/production.rb, NOT in an initializer -- the initializer
    # only disables Logtail's HTTP events, which would otherwise serialize raw
    # headers and cookies past Rails' parameter filters. Both keys are unset here
    # and deliberately not threaded into the compose x-rails-env anchor.
    "logtail"       => { initializer: nil, env: %w[LOGTAIL_API_KEY LOGTAIL_INGESTING_HOST] },
    "logtail-rack"  => { initializer: nil, env: %w[LOGTAIL_API_KEY LOGTAIL_INGESTING_HOST] },
    "logtail-rails" => { initializer: nil, env: %w[LOGTAIL_API_KEY LOGTAIL_INGESTING_HOST] }
  }.freeze

  # Substrings that identify an analytics/telemetry SDK in Gemfile.lock.
  TELEMETRY_GEM_PATTERNS = %w[
    posthog sentry skylight newrelic ddtrace datadog honeybadger bugsnag
    logtail betterstack logdna papertrail loggly sumologic
    rollbar scout_apm appsignal mixpanel segment amplitude analytics-ruby
    langfuse opentelemetry elastic-apm instana airbrake
  ].freeze

  test "no telemetry gem appears that this fork has not reviewed" do
    locked = File.read(Rails.root.join("Gemfile.lock"))
      .scan(/^    ([a-z0-9_-]+) \(/).flatten.uniq

    found = locked.select { |gem| TELEMETRY_GEM_PATTERNS.any? { |p| gem.include?(p) } }
    unreviewed = found - KNOWN_TELEMETRY.keys

    assert_empty unreviewed,
      "New telemetry/analytics gem(s) #{unreviewed.inspect} appeared. STOP: confirm what they " \
      "transmit and how they are gated, disable them in production (.env AND the compose " \
      "x-rails-env anchor), then add them to KNOWN_TELEMETRY. Privacy rule: nothing leaves the box."
  end

  test "every known telemetry integration is still ENV-gated, never on by default in code" do
    KNOWN_TELEMETRY.each do |gem, config|
      next unless config[:initializer]

      path = Rails.root.join("config/initializers", config[:initializer])
      assert path.exist?, "#{config[:initializer]} vanished -- re-verify how #{gem} is now configured and gated."

      source = path.read

      # Deliberately a mention check, not a structural one: these initializers
      # gate in different shapes (sentry/langfuse branch on ENV directly;
      # posthog assigns ENV to a config object and branches on that), so a
      # same-line regex produces false failures. The risk this actually catches
      # is upstream RENAMING or REMOVING the variable our deploy config sets --
      # which would silently turn our opt-out into a no-op. Structural gating is
      # covered by the unconditional-construction test and the Langfuse test.
      assert config[:env].any? { |var| source.include?(var) },
        "#{config[:initializer]} no longer references any of #{config[:env].inspect}. Our " \
        "production relies on those being unset/false to keep #{gem} inert; if upstream " \
        "renamed or removed the gate, this may now transmit. Re-check the initializer and " \
        "update .env AND the compose x-rails-env anchor before shipping."
    end
  end

  # The specific trap: our production disables PostHog by setting
  # POSTHOG_FEEDBACK_ENABLED=false. If upstream renames that variable, our
  # setting becomes a dead no-op and telemetry turns itself back on, silently.
  test "the PostHog opt-out knob our production relies on still exists by name" do
    source = Rails.root.join("config/initializers", POSTHOG_INITIALIZER).read

    assert_includes source, "POSTHOG_FEEDBACK_ENABLED",
      "POSTHOG_FEEDBACK_ENABLED is gone from #{POSTHOG_INITIALIZER}. Production sets this to false to stop " \
      "the daily web_ui_served_daily event (which includes the requester IP with geo-IP enabled). " \
      "If it was renamed, update .env AND the compose x-rails-env anchor to the new name BEFORE " \
      "deploying, or analytics resumes without anyone noticing."
  end

  test "no telemetry client is constructed unconditionally" do
    # Looks for CONSTRUCTION, not mention. An earlier version flagged any file
    # that named an SDK without a conditional, which wrongly failed
    # logtail.rb -- a file whose entire content is an unconditional
    # `HTTPEvents.enabled = false`, i.e. the safest thing it could possibly do.
    construction = /\b(?:[A-Z]\w*::)*[A-Z]\w*\.(?:new|configure|init|start)\b/

    Dir[Rails.root.join("config/initializers/*.rb")].each do |file|
      source = File.read(file).lines.reject { |line| line.strip.start_with?("#") }.join
      next unless TELEMETRY_GEM_PATTERNS.any? { |p| source.downcase.include?(p) }
      next unless source.match?(construction)

      assert_match(/\bif\b|\bunless\b|\.present\?|ENV\[|ENV\.fetch/, source,
        "#{File.basename(file)} constructs a telemetry client with no conditional or ENV " \
        "lookup guarding it. Verify it cannot transmit anything before shipping.")
    end
  end

  # OpenTelemetry is only safe here because it is never configured globally.
  # A global `OpenTelemetry::SDK.configure`, an auto-instrumentation gem, or a
  # tracer_provider assignment would read OTEL_EXPORTER_OTLP_ENDPOINT and could
  # start exporting spans with no Langfuse key set at all -- bypassing the gate
  # every other check in this file relies on.
  #
  # One exception, reviewed 2026-11-15: upstream's AI "metadata" tracing mode
  # sets the global tracer provider, but only from Ai::Instrumentation's
  # :metadata branch, which needs OTLP_ENDPOINT set. The tests after this one
  # pin that gate; preflight-privacy.sh refuses a deploy with OTLP_ENDPOINT set.
  OTEL_GLOBAL_ALLOWED = %w[app/models/ai/instrumentation/metadata_tracing.rb].freeze

  test "OpenTelemetry is never configured globally" do
    offenders = Dir[Rails.root.join("{app,lib,config}/**/*.rb")].select do |file|
      File.read(file).match?(/OpenTelemetry::SDK\.configure|OpenTelemetry\.tracer_provider\s*=|use_all\b/)
    end

    assert_empty offenders.map { |f| f.sub("#{Rails.root}/", "") } - OTEL_GLOBAL_ALLOWED,
      "OpenTelemetry is configured globally. It must only be instantiated inside the " \
      "LANGFUSE_* guard in config/initializers/langfuse.rb. A global setup reads " \
      "OTEL_EXPORTER_OTLP_ENDPOINT and can transmit without any Langfuse key being set."
  end

  test "AI metadata tracing stays off unless OTLP_ENDPOINT is set" do
    assert_equal :off, Ai::Instrumentation.mode(env: {}),
      "AI tracing must default to :off. With no OTLP_ENDPOINT and no Langfuse keys, " \
      "this instance would start exporting AI spans somewhere."
    assert_equal :off, Ai::Instrumentation.mode(env: { "OTEL_EXPORTER_OTLP_ENDPOINT" => "https://x.example" }),
      "The standard OTEL_* variable must not switch tracing on by itself."

    # Proves the gate is what keeps it off, not a path that is broken anyway.
    assert_equal :metadata, Ai::Instrumentation.mode(env: { "OTLP_ENDPOINT" => "https://x.example" }),
      "OTLP_ENDPOINT no longer selects metadata mode -- upstream renamed the gate. Re-check " \
      "Ai::Instrumentation and update preflight-privacy.sh to refuse the new variable."

    before = OpenTelemetry.tracer_provider
    Ai::Instrumentation::MetadataTracing.expects(:enable).never
    Ai::Instrumentation.start_tracing!(env: {})
    assert_same before, OpenTelemetry.tracer_provider,
      "start_tracing! replaced the global tracer provider with no OTLP_ENDPOINT set."
  end

  test "the global tracer is only built from the OTLP_ENDPOINT-gated branch" do
    callers = Dir[Rails.root.join("{app,lib,config}/**/*.rb")].select do |file|
      File.read(file).match?(/MetadataTracing\.enable\b/)
    end.map { |f| f.sub("#{Rails.root}/", "") }

    assert_equal [ "app/models/ai/instrumentation.rb" ], callers,
      "MetadataTracing.enable is now called from #{callers.inspect}. Only Ai::Instrumentation's " \
      ":metadata branch (gated on OTLP_ENDPOINT) may set the global tracer provider."
  end

  # posthog-rails ships a railtie that captures exceptions (and can instrument
  # requests) as soon as it is loaded. Upstream declares it `require: false`
  # and loads only the core client from 00_posthog.rb, which is what keeps it
  # behind POSTHOG_KEY / POSTHOG_FEEDBACK_ENABLED.
  test "posthog-rails is never auto-loaded" do
    gemfile = Rails.root.join("Gemfile").read
    entry = gemfile[/^\s*gem\s+["']posthog-rails["'].*$/]
    if entry
      assert_match(/require:\s*false/, entry,
        "posthog-rails is no longer `require: false` in the Gemfile, so its railtie loads " \
        "on boot and can send exceptions to PostHog. Restore `require: false`.")
    end

    offenders = Dir[Rails.root.join("{app,lib,config}/**/*.rb")].select do |file|
      File.read(file).match?(%r{require\s+["']posthog[-/]rails|PostHog::Rails})
    end
    assert_empty offenders.map { |f| f.sub("#{Rails.root}/", "") },
      "Something loads posthog-rails explicitly. Its railtie auto-captures exceptions -- " \
      "confirm it is gated before allowlisting."
  end

  test "no OpenTelemetry auto-instrumentation gem is present" do
    locked = File.read(Rails.root.join("Gemfile.lock")).scan(/^    (opentelemetry-instrumentation[a-z0-9_-]*) \(/).flatten
    assert_empty locked,
      "An OpenTelemetry auto-instrumentation gem appeared. Those hook HTTP/DB calls " \
      "and export automatically -- confirm what it transmits before allowlisting."
  end

  # Langfuse now pulls in the OpenTelemetry exporter, so its gate matters more
  # than before: the tracer must be CONSTRUCTED inside the key check, not merely
  # mention the keys. Deleting the `if` while leaving ENV.fetch in the
  # constructor passed the mention check above, so this asserts the structure.
  test "the Langfuse tracer is constructed only inside its key gate" do
    source = Rails.root.join("config/initializers/langfuse.rb").read
    gate = source[/^if .*LANGFUSE_PUBLIC_KEY.*LANGFUSE_SECRET_KEY.*$/]

    assert gate,
      "config/initializers/langfuse.rb no longer opens with an `if` on both LANGFUSE_PUBLIC_KEY " \
      "and LANGFUSE_SECRET_KEY. Without that gate the OpenTelemetry exporter can be built and " \
      "start a background export thread with no key configured."

    # Upstream has changed this constructor before (Langfuse.configure ->
    # LangfuseTracing.new when it moved onto OpenTelemetry), so accept either
    # and fail loudly if it becomes something new we have not reviewed.
    ctor = [ "LangfuseTracing.new", "Langfuse.configure" ].find { |c| source.include?(c) }
    assert ctor,
      "langfuse.rb no longer uses a known constructor (LangfuseTracing.new / Langfuse.configure). " \
      "Upstream changed how tracing is set up -- re-read the file and confirm it still cannot " \
      "transmit without LANGFUSE_* set, then update this guard."

    assert_operator source.index(ctor), :>, source.index(gate),
      "#{ctor} runs before/outside the LANGFUSE_* gate in langfuse.rb."
  end

  # Logs from a personal-finance app are sensitive, so the remote logger must
  # stay behind its keys. The gate lives in production.rb, not an initializer.
  test "Logtail ships logs only when both of its keys are set" do
    # Conditional on Logtail actually being installed: the gems arrive with an
    # upstream sync, and "not present" is trivially safe. The moment they ARE
    # present, the gate becomes mandatory.
    skip "logtail not installed" unless logtail_installed?

    source = Rails.root.join("config/environments/production.rb").read

    assert_match(/ENV\["LOGTAIL_API_KEY"\]\.present\?\s*&&\s*ENV\["LOGTAIL_INGESTING_HOST"\]\.present\?/, source,
      "production.rb no longer requires BOTH LOGTAIL_API_KEY and LOGTAIL_INGESTING_HOST " \
      "before building the remote logger. If upstream loosened or renamed that gate, this " \
      "instance could start shipping application logs off-box.")
  end

  # Logtail's Rack HTTP events serialize raw headers (credentials, cookies) and
  # query strings, bypassing Rails' parameter filtering entirely.
  test "Logtail HTTP events stay disabled" do
    skip "logtail not installed" unless logtail_installed?

    path = Rails.root.join("config/initializers/logtail.rb")
    assert path.exist?,
      "logtail gems are installed but config/initializers/logtail.rb is gone -- that file is " \
      "what disables Rack HTTP events. Without it, raw headers and cookies can reach the logs."
    source = path.read

    assert_match(/Logtail::Integrations::Rack::HTTPEvents\.enabled\s*=\s*false/, source,
      "logtail.rb no longer disables Rack HTTP events. Those serialize raw headers and " \
      "query strings past Rails' filters, so re-enabling them would put credentials and " \
      "cookies into whatever log destination is configured.")
  end

  # --- Institution logo lookups (upstream #4141, merged 2026-11-08) ---
  #
  # Upstream added automatic account-icon fetching with no off switch. Finding an
  # icon means sending the institution's domain to Google, DuckDuckGo and Yandex
  # and its name to the Apple App Store, Google Play and RuStore -- for every
  # account, on create, on domain change, and again nightly for any account
  # without a logo. Plaid fills institution_domain in, so every account here
  # would be looked up. That is not analytics, so the gem/initializer guards
  # above do not see it, but it discloses which banks this family uses to
  # parties this instance otherwise never contacts.
  #
  # The fork adds ACCOUNT_LOGO_FETCH_ENABLED and leaves it off. These tests are
  # the tripwire: a sync that drops the gate, renames the switch, or flips the
  # default fails here.
  test "institution logo lookups are off unless explicitly enabled" do
    with_env_overrides("ACCOUNT_LOGO_FETCH_ENABLED" => nil) do
      assert_not Account::LogoFetcher.remote_lookups_enabled?,
        "Institution logo lookups must default to OFF. With no ACCOUNT_LOGO_FETCH_ENABLED " \
        "set, this instance would start telling Google, DuckDuckGo, Yandex and the app " \
        "stores which banks the family uses."
    end

    # Only the exact string "true" opts in -- not "1", not "false", not any
    # other truthy-looking value an operator might set by accident.
    { "true" => true, "false" => false, "1" => false, "TRUE" => false, "" => false }.each do |value, expected|
      with_env_overrides("ACCOUNT_LOGO_FETCH_ENABLED" => value) do
        assert_equal expected, Account::LogoFetcher.remote_lookups_enabled?,
          "ACCOUNT_LOGO_FETCH_ENABLED=#{value.inspect} should resolve to #{expected}."
      end
    end
  end

  test "disabled logo lookups make no outbound request" do
    account = accounts(:depository)
    account.update_column(:institution_domain, "chase.com")

    # Any HTTP at all is a failure: this is the whole point of the switch.
    Account::LogoFetcher::Client.any_instance.expects(:get).never
    Account::LogoFetcher::Client.any_instance.expects(:json).never

    with_env_overrides("ACCOUNT_LOGO_FETCH_ENABLED" => nil) do
      fetcher = Account::LogoFetcher.new(account)

      assert_equal [], fetcher.candidates,
        "LogoFetcher#candidates must return nothing while lookups are disabled."
      assert_equal [], fetcher.candidates(for_picker: false),
        "The automatic path must return nothing while lookups are disabled."
      assert_not fetcher.fetch(auto: true),
        "LogoFetcher#fetch must refuse while lookups are disabled."
      assert_not fetcher.fetch(source: "google"),
        "An explicit source must not bypass the switch -- fetch(source:) reaches the " \
        "network through icon_for, not through candidates."
    end
  end

  test "disabled logo lookups keep both logo jobs inert" do
    account = accounts(:depository)
    account.update_column(:institution_domain, "chase.com")

    with_env_overrides("ACCOUNT_LOGO_FETCH_ENABLED" => nil) do
      Account::LogoFetcher.any_instance.expects(:fetch).never
      AccountLogoFetchJob.new.perform(account)

      # perform_paced must not enqueue, so a disabled instance never builds a
      # backlog of jobs that would all fire if the switch were flipped later.
      assert_no_enqueued_jobs(only: AccountLogoFetchJob) do
        AccountLogoFetchJob.perform_paced(account)
        AccountLogoBackfillJob.new.perform
      end
    end
  end

  # Proves the switch is the thing stopping the traffic, rather than the path
  # being broken anyway -- a guard that passes for the wrong reason is worse
  # than no guard, because it goes on passing after the gate is removed.
  test "enabling logo lookups does reach the network" do
    account = accounts(:depository)
    account.update_column(:institution_domain, "chase.com")

    requested = []
    Account::LogoFetcher::Client.any_instance.stubs(:get).with { |url, **| requested << url; true }.returns(nil)
    Account::LogoFetcher::Client.any_instance.stubs(:json).with { |url| requested << url; true }.returns(nil)

    with_env_overrides("ACCOUNT_LOGO_FETCH_ENABLED" => "true") do
      Account::LogoFetcher.new(account).candidates(for_picker: false)
    end

    assert requested.any? { |url| url.include?("chase.com") },
      "With the switch on, no request carried the institution domain. The gate under " \
      "test may no longer be what blocks these lookups -- re-check LogoFetcher before " \
      "trusting the tests above."
  end

  test "every logo egress path still consults the switch" do
    {
      "app/models/account/logo_fetcher.rb"    => 2,
      "app/jobs/account_logo_fetch_job.rb"    => 2,
      "app/jobs/account_logo_backfill_job.rb" => 1
    }.each do |path, expected|
      source = Rails.root.join(path).read
      found = source.scan(/remote_lookups_enabled\?/).size

      assert_operator found, :>=, expected,
        "#{path} has #{found} reference(s) to remote_lookups_enabled? but needs at least " \
        "#{expected}. An upstream merge probably dropped a fork guard, which would silently " \
        "re-enable institution logo lookups. Re-add the gate; do not lower this number."
    end
  end

  private
    def logtail_installed?
      File.read(Rails.root.join("Gemfile.lock")).match?(/^    logtail(-rails|-rack)? \(/)
    end
end
