#!/usr/bin/env ruby
# frozen_string_literal: true

# Severity of a found bug, COMPUTED from yes/no facts, never self-asserted by whoever found it.
# Who caused a bug decides which PR fixes it. It says nothing about how serious the bug is, so there is
# no input for it, and a card that offers one is refused. Stdlib only.
#
#   ruby bug_triage.rb findings.yaml   # exit 0 = nothing serious, 1 = critical or major found,
#                                      #      2 = malformed, 3 = a fact is missing or unknown
#
# findings:
#   - id: D1
#     summary: editing a quote for an archived customer moves it to another customer
#     facts:
#       live:     { answer: yes, evidence: "2 production drafts have an archived customer" }
#       security: { answer: no,  evidence: "both customers belong to the same roaster" }
#       data:     { answer: yes, evidence: "quote 51 moved from customer 58 to 33" }

require "yaml"

# Harm, worst first. The first yes sets the severity, and the facts after it aren't needed.
HARM = [
  ["security", "critical", "Can someone see, change or do something they may not, even with a forged request?"],
  ["data", "critical", "Is data or money lost, wrong, or saved to the wrong record?"],
  ["blocked", "critical", "Is a user unable to finish a task, with no other way in the product to do it?"],
  ["broken", "major", "Does a feature do something other than what it says?"]
].freeze
LIVE = "Is the affected code in production?"
FACTS = ["live", *HARM.map(&:first)].freeze
BLAME = /pre[-_ ]?existing|caused|introduced|regression|origin|blame|older|severity/i

ACTIONS = {
  ["critical", true] => "FIX NOW — before any other work, in its own PR",
  ["major", true] => "FIX NEXT — before new feature work, in its own PR",
  ["critical", false] => "FIX BEFORE IT SHIPS",
  ["major", false] => "FIX BEFORE IT SHIPS",
  ["minor", true] => "FILE A CARD",
  ["minor", false] => "FILE A CARD"
}.freeze
RANK = %w[critical major minor].freeze

class Finding
  attr_reader :gaps, :severity, :path

  def initialize(doc, index)
    @doc = doc.is_a?(Hash) ? doc : {}
    @index = index
    @gaps = []
    @path = []
    grade
  end

  def label = "#{@doc['id'] || "findings[#{@index}]"} #{@doc['summary']}".strip
  def action = ACTIONS.fetch([severity, @live])
  def order = [RANK.index(severity), @live ? 0 : 1, @index]

  private

  def grade
    %w[id summary].each { |k| @gaps << "missing '#{k}'" if @doc[k].to_s.strip.empty? }
    facts = @doc["facts"].is_a?(Hash) ? @doc["facts"] : {}
    ((@doc.keys - %w[id summary facts]) + (facts.keys - FACTS)).each do |k|
      @gaps << if k.to_s.match?(BLAME)
                 "'#{k}' is not an input — who caused a bug picks the PR, and severity is computed from the facts"
               else
                 "unknown key '#{k}'"
               end
    end
    @live = answer(facts, "live", LIVE)
    HARM.each do |name, severity, question|
      hit = answer(facts, name, question)
      return @severity = severity if hit
      return if hit.nil?
    end
    @severity = "minor"
  end

  # true, false, or nil when the fact can't be used yet
  def answer(facts, name, question)
    fact = facts[name]
    value = fact.is_a?(Hash) ? fact["answer"] : nil
    value = { "yes" => true, "no" => false }.fetch(value.to_s.downcase, value)
    if value != true && value != false
      @gaps << "#{name}: find out — #{question}"
      return nil
    end
    if fact["evidence"].to_s.strip.empty?
      @gaps << "#{name}: no evidence for '#{value ? 'yes' : 'no'}' — #{question}"
      return nil
    end
    @path << "#{name}=#{value ? 'yes' : 'no'}"
    value
  end
end

path = ARGV[0] or abort("usage: ruby bug_triage.rb <findings.yaml>")
begin
  doc = YAML.safe_load(File.read(path))
rescue StandardError => e
  warn "MALFORMED: #{e.message}"
  exit 2
end
unless doc.is_a?(Hash) && doc["findings"].is_a?(Array)
  warn "MALFORMED: expected a top-level 'findings' list"
  exit 2
end

findings = doc["findings"].each_with_index.map { |f, i| Finding.new(f, i) }
ungraded, graded = findings.partition { |f| f.gaps.any? }
graded.sort_by(&:order).each do |f|
  puts "#{f.severity.upcase} — #{f.label}", "  #{f.path.join(' -> ')}", "  #{f.action}"
end
ungraded.each do |f|
  puts "NOT GRADED — #{f.label}"
  f.gaps.each { |g| puts "  - #{g}" }
end

serious = graded.count { |f| f.severity != "minor" }
if ungraded.any?
  puts "TRIAGE: INCOMPLETE — #{ungraded.size} not graded, #{serious} critical or major so far"
  exit 3
end
puts "TRIAGE: #{serious.zero? ? 'PASS' : 'FAIL'} — #{serious} critical or major of #{findings.size}"
exit(serious.zero? ? 0 : 1)
