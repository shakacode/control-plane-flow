# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "tmpdir"

describe GithubFlowReadinessService do
  let(:playground) { Pathname.new(Dir.mktmpdir("cpflow-github-flow-readiness-service")) }
  let(:service) { described_class.new(root_path: playground) }
  let(:ruby_version) { "3.3.7" }

  before do
    FileUtils.mkdir_p(playground.join("config"))
    FileUtils.mkdir_p(playground.join("bin"))
    File.write(playground.join("bin/rails"), "#!/usr/bin/env ruby\n")
    File.write(playground.join("config/application.rb"), "# app\n")
    File.write(playground.join("config.ru"), "run Rails.application\n")
    File.write(playground.join("Dockerfile"), "FROM ruby:3.3.7\n")
    File.write(playground.join(".ruby-version"), "#{ruby_version}\n")
    File.write(playground.join("Gemfile"), gemfile_contents)
    File.write(playground.join("Gemfile.lock"), gemfile_lock_contents)
    File.write(playground.join("package.json"), package_json_contents)
    File.write(playground.join("config/database.yml"), database_yml) if database_yml
  end

  after do
    FileUtils.remove_entry(playground.to_s) if playground.exist?
  end

  def bundler_version
    "2.5.22"
  end

  def database_yml
    nil
  end

  def gemfile_contents
    <<~GEMFILE
      source "https://rubygems.org"
      gem "rails", "8.0.2.1"
      gem "react_on_rails", "= 16.4.0"
    GEMFILE
  end

  def gemfile_lock_contents
    <<~LOCKFILE
      GEM
        remote: https://rubygems.org/
        specs:
          rails (8.0.2.1)
          react_on_rails (16.4.0)

      DEPENDENCIES
        rails (= 8.0.2.1)
        react_on_rails (= 16.4.0)

      BUNDLED WITH
         #{bundler_version}
    LOCKFILE
  end

  def package_json_contents
    JSON.pretty_generate(
      {
        name: "demo-app",
        dependencies: npm_dependencies
      }
    )
  end

  def npm_dependencies
    {
      "react-on-rails" => "16.4.0"
    }
  end

  it "passes for a modern repo when exact pins are available" do
    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.blockers?).to be(false)
    expect(service.results.map(&:message)).to include("Ruby 3.3.7 is modern enough for rollout.")
    expect(service.results.map(&:message)).to include(
      "Checked 2 exact-pinned direct Ruby gems; all appear available on RubyGems."
    )
    expect(service.results.map(&:message)).to include(
      "Checked 1 exact-pinned direct npm package; all appear available on npm."
    )
  end

  it "fails when no production Dockerfile is present" do
    File.delete(playground.join("Dockerfile"))

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.blockers?).to be(true)
    expect(service.results.map(&:message)).to include(
      "No production Dockerfile found at `Dockerfile` or `.controlplane/Dockerfile`. " \
      "Add and validate one before generating the Control Plane GitHub flow."
    )
  end

  it "does not execute Ruby from the target Gemfile while checking readiness" do
    sentinel_path = playground.join("gemfile-side-effect.txt")
    File.write(playground.join("Gemfile"), <<~GEMFILE)
      File.write("#{sentinel_path}", "executed")
      source "https://rubygems.org"
      gem "rails", "8.0.2.1"
      gem "react_on_rails", "= 16.4.0"
    GEMFILE

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    service.results

    expect(sentinel_path).not_to exist
  end

  it "treats exact Ruby gem pins without patch segments as available when RubyGems normalizes them" do
    File.write(playground.join("Gemfile"), <<~GEMFILE)
      source "https://rubygems.org"
      gem "react_on_rails", "= 16.6"
      gem "shakapacker", "= 10.0"
    GEMFILE
    File.write(playground.join("Gemfile.lock"), <<~LOCKFILE)
      GEM
        remote: https://rubygems.org/
        specs:
          react_on_rails (16.6.0)
          shakapacker (10.0.0)

      DEPENDENCIES
        react_on_rails (= 16.6)
        shakapacker (= 10.0)

      BUNDLED WITH
         #{bundler_version}
    LOCKFILE

    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.6.0"])
    allow(service).to receive(:fetch_rubygems_versions).with("shakapacker").and_return(["10.0.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.blockers?).to be(false)
    expect(service.results.map(&:message)).to include(
      "Checked 2 exact-pinned direct Ruby gems; all appear available on RubyGems."
    )
  end

  it "reports legacy toolchains and unavailable direct pins as blockers" do
    File.write(playground.join(".ruby-version"), "2.5.1\n")
    File.write(playground.join("Gemfile"), <<~GEMFILE)
      source "https://rubygems.org"
      gem "react_on_rails", "= 15.0.0"
    GEMFILE
    File.write(playground.join("Gemfile.lock"), <<~LOCKFILE)
      GEM
        remote: https://rubygems.org/
        specs:
          react_on_rails (15.0.0)

      DEPENDENCIES
        react_on_rails (= 15.0.0)

      BUNDLED WITH
         1.12.3
    LOCKFILE
    File.write(
      playground.join("package.json"),
      JSON.pretty_generate(
        {
          name: "demo-app",
          dependencies: {
            "react-on-rails-rsc" => "16.4.0"
          }
        }
      )
    )

    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return([])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails-rsc").and_return([])

    expect(service.blockers?).to be(true)
    expect(service.results.map(&:message)).to include(
      "Ruby 2.5.1 is legacy. Upgrade the repo toolchain before adding the GitHub flow."
    )
    expect(service.results.map(&:message)).to include(
      "Bundler 1.12.3 is legacy. Upgrade the repo toolchain before adding the GitHub flow."
    )
    expect(service.results.map(&:message)).to include(
      "Direct Ruby gem versions not available on RubyGems: `react_on_rails@15.0.0`."
    )
    expect(service.results.map(&:message)).to include(
      "Direct npm package versions not available on npm: `react-on-rails-rsc@16.4.0`."
    )
  end

  it "reports both unavailable and unknown exact pins from the same registry" do
    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return([])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(nil)
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    messages = service.results.map(&:message)

    expect(service.blockers?).to be(true)
    expect(messages).to include("Direct Ruby gem versions not available on RubyGems: `rails@8.0.2.1`.")
    expect(messages).to include(
      "Could not verify some exact-pinned Ruby gems against RubyGems: `react_on_rails@16.4.0`."
    )
  end

  it "treats Ruby 3.1 as legacy" do
    File.write(playground.join(".ruby-version"), "3.1.7\n")

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.blockers?).to be(true)
    expect(service.results.map(&:message)).to include(
      "Ruby 3.1.7 is legacy. Upgrade the repo toolchain before adding the GitHub flow."
    )
  end

  it "warns about git-sourced gems and SQLite production" do
    File.write(playground.join("Gemfile"), <<~GEMFILE)
      source "https://rubygems.org"
      gem "rails", "8.0.2.1"
      gem "private-gem", github: "org/private-gem"
    GEMFILE
    File.write(playground.join("Gemfile.lock"), <<~LOCKFILE)
      GIT
        remote: https://github.com/org/private-gem.git
        revision: 1234567890abcdef1234567890abcdef12345678
        specs:
          private-gem (0.1.0)

      GEM
        remote: https://rubygems.org/
        specs:
          rails (8.0.2.1)

      DEPENDENCIES
        private-gem!
        rails (= 8.0.2.1)

      BUNDLED WITH
         #{bundler_version}
    LOCKFILE
    File.write(playground.join("config/database.yml"), <<~YAML)
      default: &default
        adapter: sqlite3

      production:
        <<: *default
        database: db/production.sqlite3
    YAML

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.results.map(&:status)).to include(:warn, :info)
    expect(service.results.map(&:message).join("\n")).to include("git/path or non-public gem sources")
    expect(service.results.map(&:message).join("\n")).to include("Production database config uses SQLite")
  end

  it "does not report SQLite production when production overrides a SQLite default adapter" do
    File.write(playground.join("config/database.yml"), <<~YAML)
      default: &default
        adapter: sqlite3

      production:
        <<: *default
        adapter: postgresql
        database: demo_app_production
    YAML

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.results.map(&:message).join("\n")).not_to include("Production database config uses SQLite")
  end

  it "does not report SQLite production when production uses DATABASE_URL over a SQLite default adapter" do
    File.write(playground.join("config/database.yml"), <<~YAML)
      default: &default
        adapter: sqlite3

      production:
        <<: *default
        url: <%= ENV.fetch("DATABASE_URL") %>
    YAML

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.results.map(&:message).join("\n")).not_to include("Production database config uses SQLite")
  end

  it "does not infer SQLite production from database.yml that contains ERB" do
    File.write(playground.join("config/database.yml"), <<~YAML)
      default: &default
        adapter: sqlite3

      production:
        <<: *default
        <% if ENV["USE_POSTGRES"] %>
        adapter: postgresql
        <% else %>
        adapter: sqlite3
        <% end %>
    YAML

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    expect(service.results.map(&:message).join("\n")).not_to include("Production database config uses SQLite")
  end

  it "marks unfinished registry lookups as unknown after the wall-clock deadline" do
    stub_const("GithubFlowReadinessService::REGISTRY_FETCH_TIMEOUT_SECONDS", 0.01)
    dependency = { name: "slow-package", exact_version: "1.0.0" }

    results = service.send(
      :fetch_availability_in_parallel,
      [dependency],
      proc do
        sleep 0.05
        true
      end
    )

    expect(results).to eq([[dependency, nil]])
    sleep 0.1
    expect(results).to eq([[dependency, nil]])
  end

  it "warns about direct gems from non-public rubygems sources instead of checking rubygems.org" do
    File.write(playground.join("Gemfile"), <<~GEMFILE)
      source "https://gems.example.com"
      gem "private-gem", "= 1.2.3"
    GEMFILE
    File.write(playground.join("Gemfile.lock"), <<~LOCKFILE)
      GEM
        remote: https://gems.example.com/
        specs:
          private-gem (1.2.3)

      DEPENDENCIES
        private-gem (= 1.2.3)

      BUNDLED WITH
         #{bundler_version}
    LOCKFILE

    allow(service).to receive(:fetch_rubygems_versions)
    allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

    messages = service.results.map(&:message)

    expect(service).not_to have_received(:fetch_rubygems_versions)
    expect(messages.join("\n")).to include("git/path or non-public gem sources")
    expect(messages).not_to include(
      "Checked 1 exact-pinned direct Ruby gem; all appear available on RubyGems."
    )
  end

  # Issue #515: minimal containers and cron jobs run without a UTF-8 locale.
  context "when project files contain non-ASCII characters and the process has no UTF-8 locale" do
    around do |example|
      with_external_encoding(Encoding::US_ASCII) { example.run }
    end

    before do
      allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
      allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
      allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])
    end

    it "parses a package.json containing non-ASCII characters" do
      package_json = JSON.pretty_generate({ name: "demo-app", description: "Café ✓", dependencies: npm_dependencies })
      File.write(playground.join("package.json"), package_json, encoding: "UTF-8")

      expect(service.results.map(&:message)).to include(
        "Checked 1 exact-pinned direct npm package; all appear available on npm."
      )
    end

    it "still flags a path gem whose directory name contains non-ASCII characters" do
      File.write(playground.join("Gemfile.lock"), <<~LOCKFILE, encoding: "UTF-8")
        PATH
          remote: vendor/café
          specs:
            local-gem (1.0.0)

        GEM
          remote: https://rubygems.org/
          specs:
            rails (8.0.2.1)

        DEPENDENCIES
          local-gem!
          rails (= 8.0.2.1)

        BUNDLED WITH
           #{bundler_version}
      LOCKFILE

      expect(service.results.map(&:message).join("\n")).to include("git/path or non-public gem sources")
    end
  end

  it "warns when package.json cannot be parsed" do
    File.write(playground.join("package.json"), "{invalid json\n")
    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])

    expect(service.results.map(&:message)).to include(
      "Could not parse `package.json`; exact-pinned direct npm package readiness could not be fully verified."
    )
  end

  it "treats exact prerelease npm versions as exact pins to verify" do
    File.write(
      playground.join("package.json"),
      JSON.pretty_generate(
        {
          name: "demo-app",
          dependencies: {
            "@demo/widget" => "1.2.3-beta.1"
          }
        }
      )
    )

    allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
    allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
    allow(service).to receive(:fetch_npm_versions).with("@demo/widget").and_return(["1.2.3-beta.1"])

    expect(service.results.map(&:message)).to include(
      "Checked 1 exact-pinned direct npm package; all appear available on npm."
    )
  end

  it "treats invalid npm package registry URLs as unknown availability" do
    expect(service.send(:fetch_versions_from_npm, "bad package")).to be_nil
  end

  it "honors HTTPS proxy environment variables for registry HTTP requests" do
    response = instance_double(Net::HTTPSuccess)
    http = instance_spy(Net::HTTP)

    stub_env("https_proxy" => "http://proxy.example:3128")

    allow(Net::HTTP).to receive(:new).and_return(http)
    allow(http).to receive(:get).with("/api/v1/versions/rails.json").and_return(response)

    expect(service.send(:http_get, URI("https://rubygems.org/api/v1/versions/rails.json"))).to be(response)

    expect(Net::HTTP).to have_received(:new)
      .with("rubygems.org", 443, "proxy.example", 3128, nil, nil)
    expect(http).to have_received(:use_ssl=).with(true)
    expect(http).to have_received(:open_timeout=).with(5)
    expect(http).to have_received(:read_timeout=).with(5)
    expect(http).to have_received(:get).with("/api/v1/versions/rails.json")
  end

  describe "GitHub repository visibility and Actions policy lookups" do
    def build_http_response(klass, body: "", headers: {})
      response = klass.new("1.1", "200", "OK")
      headers.each { |key, value| response[key] = value }
      allow(response).to receive(:body).and_return(body)
      response
    end

    it "reads repository visibility from the GitHub API with standard headers" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      ok = build_http_response(Net::HTTPOK, body: JSON.generate({ "visibility" => "public", "private" => false }))
      allow(service).to receive(:http_get).and_return(ok)

      expect(service.fetch_github_repository_visibility("shakacode/demo-app")).to eq("public")
      expect(service).to have_received(:http_get).with(
        URI("https://api.github.com/repos/shakacode/demo-app"),
        headers: hash_including(
          "Accept" => "application/vnd.github+json",
          "X-GitHub-Api-Version" => "2022-11-28",
          "Authorization" => "Bearer env-token"
        )
      )
    end

    it "retries repository visibility unauthenticated when a token receives 403 or 404" do
      [Net::HTTPForbidden, Net::HTTPNotFound].each do |status_class|
        stub_env("GH_TOKEN" => "blocked-token", "GITHUB_TOKEN" => nil)
        current_service = described_class.new(root_path: playground)
        rejected = build_http_response(status_class, body: JSON.generate({ "message" => "Denied" }))
        ok = build_http_response(Net::HTTPOK, body: JSON.generate({ "visibility" => "public", "private" => false }))
        allow(current_service).to receive(:http_get).and_return(rejected, ok)

        expect(current_service.fetch_github_repository_visibility("shakacode/demo-app")).to eq("public")
        expect(current_service).to have_received(:http_get).with(
          URI("https://api.github.com/repos/shakacode/demo-app"),
          headers: satisfy { |headers| !headers.key?("Authorization") }
        )
      end
    end

    it "follows a same-host api.github.com redirect for renamed repositories" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      redirect = build_http_response(
        Net::HTTPMovedPermanently,
        headers: { "location" => "https://api.github.com/repositories/12345" }
      )
      ok = build_http_response(Net::HTTPOK, body: JSON.generate({ "visibility" => "public" }))
      allow(service).to receive(:http_get).and_return(redirect, ok)

      expect(service.fetch_github_repository_visibility("shakacode/old-name")).to eq("public")
      expect(service).to have_received(:http_get).with(
        URI("https://api.github.com/repositories/12345"),
        headers: hash_including("Authorization" => "Bearer env-token")
      )
    end

    it "does not follow redirects off api.github.com" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      redirect = build_http_response(
        Net::HTTPMovedPermanently,
        headers: { "location" => "https://evil.example/repos/shakacode/demo-app" }
      )
      allow(service).to receive(:http_get).and_return(redirect)

      expect(service.fetch_github_repository_visibility("shakacode/demo-app")).to be_nil
      expect(service).to have_received(:http_get).once
    end

    it "falls back to the private boolean when visibility is omitted" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      ok = build_http_response(Net::HTTPOK, body: JSON.generate({ "private" => true }))
      allow(service).to receive(:http_get).and_return(ok)

      expect(service.fetch_github_repository_visibility("shakacode/demo-app")).to eq("private")
    end

    it "fetches full details only for active repository Actions policies" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      list_ok = build_http_response(
        Net::HTTPOK,
        body: JSON.generate(
          {
            "total_count" => 2,
            "policies" => [
              { "id" => 10, "enforcement" => "active" },
              { "id" => 11, "enforcement" => "evaluate" }
            ]
          }
        )
      )
      detail_ok = build_http_response(
        Net::HTTPOK,
        body: JSON.generate({ "id" => 10, "enforcement" => "active", "rules" => [] })
      )
      allow(service).to receive(:http_get).and_return(list_ok, detail_ok)

      expect(service.fetch_github_actions_policies("shakacode/demo-app"))
        .to eq([{ "id" => 10, "enforcement" => "active", "rules" => [] }])
      expect(service).to have_received(:http_get).with(
        URI("https://api.github.com/repos/shakacode/demo-app/actions/policies?per_page=100&page=1&has_parents=false"),
        headers: hash_including("Authorization" => "Bearer env-token")
      )
      expect(service).to have_received(:http_get).with(
        URI("https://api.github.com/repos/shakacode/demo-app/actions/policies/10"),
        headers: hash_including("Authorization" => "Bearer env-token")
      )
    end

    it "returns nil for Actions policies when unauthenticated" do
      allow(service).to receive(:github_api_token).and_return(nil)

      expect(service.fetch_github_actions_policies("shakacode/demo-app")).to be_nil
    end

    it "returns nil when the policy list endpoint returns 403 or 404" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      not_found = build_http_response(Net::HTTPNotFound, body: JSON.generate({ "message" => "Not Found" }))
      allow(service).to receive(:http_get).and_return(not_found)

      expect(service.fetch_github_actions_policies("shakacode/demo-app")).to be_nil
    end

    it "returns nil when an active policy detail request fails" do
      stub_env("GH_TOKEN" => "env-token", "GITHUB_TOKEN" => nil)
      list_ok = build_http_response(
        Net::HTTPOK,
        body: JSON.generate({ "total_count" => 1, "policies" => [{ "id" => 10, "enforcement" => "active" }] })
      )
      forbidden = build_http_response(Net::HTTPForbidden, body: JSON.generate({ "message" => "Forbidden" }))
      allow(service).to receive(:http_get).and_return(list_ok, forbidden)

      expect(service.fetch_github_actions_policies("shakacode/demo-app")).to be_nil
    end

    it "falls back from environment variables to gh auth token" do
      stub_env("GH_TOKEN" => "", "GITHUB_TOKEN" => "")
      status = instance_double(Process::Status, success?: true)
      allow(Open3).to receive(:capture2).and_return(["cli-token\n", status])

      expect(service.send(:github_api_token)).to eq("cli-token")
    end

    it "returns nil when Actions policies exceed the pagination limit" do
      allow(service).to receive_messages(
        github_api_token: "test-token",
        github_api_get: { "total_count" => 999, "policies" => [{ "id" => 1, "enforcement" => "active" }] }
      )

      expect(service.fetch_github_actions_policies("shakacode/demo-app")).to be_nil
    end

    it "warns without blocking readiness end-to-end from git origin through HTTP responses" do
      stub_env("GH_TOKEN" => "blocked-token", "GITHUB_TOKEN" => nil)
      _, status = Open3.capture2("git", "-C", playground.to_s, "init", "-q")
      expect(status.success?).to be(true)
      _, status = Open3.capture2(
        "git", "-C", playground.to_s, "remote", "add", "origin", "https://github.com/shakacode/demo-app.git"
      )
      expect(status.success?).to be(true)

      allow(service).to receive(:fetch_rubygems_versions).with("rails").and_return(["8.0.2.1"])
      allow(service).to receive(:fetch_rubygems_versions).with("react_on_rails").and_return(["16.4.0"])
      allow(service).to receive(:fetch_npm_versions).with("react-on-rails").and_return(["16.4.0"])

      unauthorized = build_http_response(Net::HTTPUnauthorized, body: JSON.generate({ "message" => "Bad credentials" }))
      public_ok = build_http_response(Net::HTTPOK, body: JSON.generate({ "visibility" => "public" }))
      allow(service).to receive(:http_get).and_return(unauthorized, public_ok, unauthorized)

      expect(service.blockers?).to be(false)
      expect(service.results.map(&:message).join("\n"))
        .to include("Public repository `shakacode/demo-app` uses `pull_request_target`")
        .and include("could not be inspected with current permissions")
    end
  end
end
