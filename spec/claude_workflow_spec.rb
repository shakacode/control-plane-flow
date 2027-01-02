# frozen_string_literal: true

require "spec_helper"
require "yaml"

RSpec.describe "Claude mention workflow" do # rubocop:disable RSpec/DescribeClass
  let(:workflow) do
    YAML.safe_load_file(
      File.expand_path("../.github/workflows/claude.yml", __dir__),
      aliases: true
    )
  end

  let(:authorize_job) { workflow.fetch("jobs").fetch("authorize_claude_actor") }
  let(:claude_job) { workflow.fetch("jobs").fetch("claude") }

  def evaluate_authorize_if(github_context)
    tokens = tokenize_expression(authorize_job.fetch("if"))
    value = parse_or(tokens, github_context)
    raise "Unexpected trailing token: #{tokens.first.inspect}" unless tokens.empty?

    value
  end

  def tokenize_expression(expression)
    expression.scan(/&&|\|\||==|!=|[(),]|'[^']*'|[A-Za-z_][A-Za-z0-9_.]*|\S/).map do |token|
      classify_token(token)
    end
  end

  def classify_token(token)
    return [:string, token[1..-2]] if token.start_with?("'") && token.end_with?("'")
    return token if token.match?(/\A(&&|\|\||==|!=|[(),])\z/)
    return [:ident, token] if token.match?(/\A[A-Za-z_][A-Za-z0-9_.]*\z/)

    raise "Unexpected expression token: #{token.inspect}"
  end

  def parse_or(tokens, context)
    left = parse_and(tokens, context)
    while tokens.first == "||"
      tokens.shift
      right = parse_and(tokens, context)
      left ||= right
    end
    left
  end

  def parse_and(tokens, context)
    left = parse_comparison(tokens, context)
    while tokens.first == "&&"
      tokens.shift
      right = parse_comparison(tokens, context)
      left &&= right
    end
    left
  end

  def parse_comparison(tokens, context)
    left = parse_primary(tokens, context)
    return left unless %w[== !=].include?(tokens.first)

    operator = tokens.shift
    right = parse_primary(tokens, context)
    operator == "==" ? left == right : left != right
  end

  def parse_primary(tokens, context)
    return parse_grouped(tokens, context) if tokens.first == "("

    kind, value = tokens.shift
    return value if kind == :string
    return parse_contains?(tokens, context) if kind == :ident && value == "contains"
    raise "Expected identifier, got #{[kind, value].inspect}" unless kind == :ident

    resolve_github_path(value, context)
  end

  def parse_grouped(tokens, context)
    expect_token(tokens, "(")
    value = parse_or(tokens, context)
    expect_token(tokens, ")")
    value
  end

  def parse_contains?(tokens, context)
    expect_token(tokens, "(")
    haystack = parse_primary(tokens, context)
    expect_token(tokens, ",")
    needle = parse_primary(tokens, context)
    expect_token(tokens, ")")
    haystack.to_s.include?(needle.to_s)
  end

  def expect_token(tokens, expected)
    token = tokens.shift
    raise "Expected #{expected.inspect}, got #{token.inspect}" unless token == expected
  end

  def resolve_github_path(path, context)
    segments = path.split(".")
    raise "Unsupported expression root: #{path}" unless segments.first == "github"

    segments[1..].reduce(context) { |current, key| current.is_a?(Hash) ? current[key] : nil }
  end

  describe "bot filtering and actor permission gate" do
    it "skips bot comments, reviews, and issues mentioning @claude", :aggregate_failures do
      bot_payloads = {
        "issue_comment" => {
          "event_name" => "issue_comment",
          "event" => {
            "sender" => { "type" => "Bot" },
            "comment" => { "user" => { "type" => "Bot" }, "body" => "Please look @claude" }
          }
        },
        "pull_request_review_comment" => {
          "event_name" => "pull_request_review_comment",
          "event" => {
            "sender" => { "type" => "Bot" },
            "comment" => { "user" => { "type" => "Bot" }, "body" => "@claude check this line" }
          }
        },
        "pull_request_review" => {
          "event_name" => "pull_request_review",
          "event" => {
            "sender" => { "type" => "Bot" },
            "review" => { "user" => { "type" => "Bot" }, "body" => "Summary with @claude" }
          }
        },
        "bot-authored issue" => {
          "event_name" => "issues",
          "event" => {
            "sender" => { "type" => "Bot" },
            "issue" => { "user" => { "type" => "Bot" }, "title" => "@claude help", "body" => "" }
          }
        },
        "human assigning bot-authored issue" => {
          "event_name" => "issues",
          "event" => {
            "sender" => { "type" => "User" },
            "issue" => { "user" => { "type" => "Bot" }, "title" => "Bug", "body" => "@claude investigate" }
          }
        },
        "bot assigning human-authored issue" => {
          "event_name" => "issues",
          "event" => {
            "sender" => { "type" => "Bot" },
            "issue" => { "user" => { "type" => "User" }, "title" => "Bug", "body" => "@claude investigate" }
          }
        }
      }

      bot_payloads.each do |scenario, payload|
        expect(evaluate_authorize_if(payload)).to be(false), "expected #{scenario} to skip authorize_claude_actor"
      end
    end

    it "runs the permission gate for human mentions and skips mentions without @claude", :aggregate_failures do
      human_mentions = {
        "issue_comment" => {
          "event_name" => "issue_comment",
          "event" => {
            "sender" => { "type" => "User" },
            "comment" => { "user" => { "type" => "User" }, "body" => "@claude please review" }
          }
        },
        "pull_request_review_comment" => {
          "event_name" => "pull_request_review_comment",
          "event" => {
            "sender" => { "type" => "User" },
            "comment" => { "user" => { "type" => "User" }, "body" => "@claude check edge case" }
          }
        },
        "pull_request_review" => {
          "event_name" => "pull_request_review",
          "event" => {
            "sender" => { "type" => "User" },
            "review" => { "user" => { "type" => "User" }, "body" => "@claude follow up" }
          }
        },
        "issue body" => {
          "event_name" => "issues",
          "event" => {
            "sender" => { "type" => "User" },
            "issue" => { "user" => { "type" => "User" }, "title" => "Question", "body" => "Ask @claude" }
          }
        },
        "issue title" => {
          "event_name" => "issues",
          "event" => {
            "sender" => { "type" => "User" },
            "issue" => { "user" => { "type" => "User" }, "title" => "@claude question", "body" => nil }
          }
        }
      }

      human_mentions.each do |scenario, payload|
        expect(evaluate_authorize_if(payload)).to be(true), "expected #{scenario} to run authorize_claude_actor"
      end

      unrelated_human_comment = {
        "event_name" => "issue_comment",
        "event" => {
          "sender" => { "type" => "User" },
          "comment" => { "user" => { "type" => "User" }, "body" => "Looks good to me" }
        }
      }
      expect(evaluate_authorize_if(unrelated_human_comment)).to be(false)
    end

    it "keeps the write/admin collaborator permission gate for human actors and requesters", :aggregate_failures do
      permission_step = authorize_job.fetch("steps").find { |step| step["id"] == "permission-gate" }
      script = permission_step.fetch("with").fetch("script")

      expect(authorize_job.fetch("permissions")).to eq("contents" => "read")
      expect(authorize_job.fetch("outputs")).to eq("authorized" => "${{ steps.permission-gate.outputs.authorized }}")
      expect(script).to include(
        "github.rest.repos.getCollaboratorPermissionLevel",
        "['admin', 'write'].includes(permission.permission)",
        "hasWriteAccessFor(actor)",
        "hasWriteAccessFor(requester)",
        "core.setOutput('authorized', 'false')",
        "core.setFailed(",
        "core.setOutput('authorized', 'true')"
      )
    end
  end

  describe "claude job permissions and gating" do
    it "grants write access for comments while keeping contents read-only and gated", :aggregate_failures do
      checkout_step = claude_job.fetch("steps").find { |step| step["name"] == "Checkout repository" }
      claude_step = claude_job.fetch("steps").find { |step| step["id"] == "claude" }

      expect(workflow.fetch("permissions")).to eq({})
      expect(claude_job.fetch("needs")).to eq("authorize_claude_actor")
      expect(claude_job.fetch("if")).to eq("needs.authorize_claude_actor.outputs.authorized == 'true'")
      expect(claude_job.fetch("permissions")).to eq(
        "contents" => "read",
        "pull-requests" => "write",
        "issues" => "write",
        "id-token" => "write",
        "actions" => "read",
        "checks" => "read",
        "statuses" => "read"
      )
      expect(checkout_step.fetch("with")).to include("persist-credentials" => false)
      expect(claude_step.fetch("with")).to include(
        "github_token" => "${{ github.token }}",
        "claude_args" => "--permission-mode acceptEdits"
      )
    end
  end
end
