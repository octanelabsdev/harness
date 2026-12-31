#!/usr/bin/env ruby
# frozen_string_literal: true

# Verify a spec review: the second blind pass that reads only the diff and the card's acceptance
# criteria, and reports each criterion as met or unmet. It is a separate report from the code review
# and is never merged with it. review_verify.sh checks the report is fresh and its findings cite changed
# lines; this adds that every criterion is answered, every "met" names its evidence, and the verdict
# agrees with the criteria. Stdlib only.
#
#   ruby spec_verify.rb <card.yaml> [spec.json]   # default .claude/.review/spec.json
#   exit 0 = every criterion met; 2 = missing, malformed, or the report doesn't answer the card;
#   3 = stale (edited after the review); 4 = changes requested (a criterion unmet, or a critical finding).
#   Never 1 on purpose: Ruby exits 1 on any crash, and a crash isn't a verdict.

require "json"
require "yaml"

# With no locale set, Ruby reads as US-ASCII and raises on the "—" in review_verify.sh's messages.
Encoding.default_external = Encoding::UTF_8

def invalid(message)
  warn "spec review: #{message}"
  exit 2
end

card_path, spec_path = ARGV[0], ARGV[1] || ".claude/.review/spec.json"
invalid("usage: ruby spec_verify.rb <card.yaml> [spec.json]") unless card_path
invalid("no spec report at #{spec_path}. Run the blind-review skill's spec pass on this diff") unless File.file?(spec_path)

freshness = IO.popen(["bash", File.join(__dir__, "review_verify.sh"), spec_path], err: [:child, :out], &:read)
case $?.exitstatus
when 2 then invalid(freshness.strip.sub(/\Areview: /, ""))
when 3
  warn "spec review: #{freshness.strip.sub(/\Areview: /, "")}"
  exit 3
end

begin
  card = YAML.safe_load(File.read(card_path), permitted_classes: [Symbol])
  spec = JSON.parse(File.read(spec_path))
rescue Psych::Exception, JSON::ParserError => e
  invalid(e.message)
end
criteria = Array(card["acceptance_criteria"])
answers = Array(spec["criteria"]).group_by { |c| c["index"] }

problems = []
criteria.each_index do |i|
  answer = answers[i]&.first
  next problems << "criterion #{i} is not answered" unless answer
  next problems << "criterion #{i} has status '#{answer['status']}', not met or unmet" unless %w[met unmet].include?(answer["status"])
  problems << "criterion #{i} is met but names no evidence (a file:line or a test)" if answer["status"] == "met" && answer["evidence"].to_s.strip.empty?
end
extra = answers.keys - criteria.each_index.to_a
problems << "criteria #{extra.inspect} are not on the card (#{criteria.size} criteria)" if extra.any?
invalid(problems.join("; ")) if problems.any?

unmet = criteria.each_index.reject { |i| answers[i].first["status"] == "met" }
critical = Array(spec["findings"]).count { |f| f["severity"] == "critical" }
expected = unmet.empty? && critical.zero? ? "pass" : "changes-requested"
invalid("verdict is '#{spec['verdict']}' but the criteria and findings say #{expected}") unless spec["verdict"] == expected
exit 0 if expected == "pass"

warn "spec review: changes requested"
unmet.each { |i| warn "  - criterion #{i} unmet: then #{criteria[i]['then']}" }
warn "  - #{critical} critical finding(s); see #{spec_path}" if critical.positive?
exit 4
