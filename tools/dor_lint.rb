#!/usr/bin/env ruby
# frozen_string_literal: true

# Definition-of-Ready gate for Story Writer inputs.
# Deterministic poka-yoke: a story YAML either PASSES or is NOT-READY with the
# exact gaps named. The DoR verdict is COMPUTED here, never self-asserted by the
# author. Stdlib only — no gems, so it runs anywhere.
#
#   ruby dor_lint.rb story.yaml        # exit 0 = PASSED, 1 = NOT-READY, 2 = malformed

require "yaml"

VAGUE_TERMS = %w[
  positive negative valid invalid correct incorrect appropriate reasonable
  proper nice fast quick snappy slow good better best pretty prettier
  clean weird robust scalable efficient intuitive seamless modern simple
  several some various roughly approximately handful many few
  soon eventual manageable enough awhile sometime ongoing periodic
  occasional sizable lots plenty
].freeze

# Multi-word vagueness a single-word scan misses. Unambiguous duration/quantity hedges.
VAGUE_PHRASES = ["a while", "some time", "a bit", "a lot", "a few", "and so on", "etc", "as needed", "or so"].freeze

OUTCOME_TYPES = %w[rendered redirect email db_change validation_error flash].freeze
# A budget is the context-warning step where the build session stops and reports (S/M/L = first/second/third).
# L is the most one fresh session takes on, so a card with no size, or a bigger one, gets split.
BUDGETS = %w[S M L].freeze
EDGE_TYPES = %w[blocks].freeze
THRESHOLD = /(>=|<=|>|<|minimum|maximum|at least|at most|greater than|less than|no more than|no less than)/i

class Lint
  def initialize(doc, glossary: {})
    @doc = doc
    @glossary = glossary
    @violations = []
  end

  def run
    return fail_structure unless @doc.is_a?(Hash)
    # Every check is nil/empty-safe, so run them all and report every gap at once
    # (a refinement list, not one-at-a-time whack-a-mole).
    check_required
    check_source
    check_out_of_scope
    check_business_rules
    check_acceptance_criteria
    check_coverage
    check_thresholds
    check_vague
    check_budget
    check_dependencies
    check_glossary
    check_open_questions
    report
  end

  private

  def v(msg) = @violations << msg

  def check_required
    # Presence only. Array-emptiness is reported by the dedicated checks below,
    # with a more useful message, so we don't double-flag it here.
    %w[id title source operator goal].each do |k|
      val = @doc[k]
      v("missing required field: #{k}") if val.nil? || val.to_s.strip.empty?
    end
    %w[business_rules acceptance_criteria out_of_scope].each do |k|
      v("missing required field: #{k}") if @doc[k].nil?
    end
  end

  def check_source
    v("source is present but empty — cite the authority (e.g. 'AWDWR C3')") if @doc["source"].to_s.strip.empty?
  end

  def check_out_of_scope
    v("out_of_scope must be non-empty — state exclusions explicitly (prevents scope creep)") if Array(@doc["out_of_scope"]).empty?
  end

  def rules = Array(@doc["business_rules"])
  def acs   = Array(@doc["acceptance_criteria"])

  def check_business_rules
    v("business_rules must be non-empty — a story with no rules cannot be graded") if rules.empty?
    rules.each_with_index do |r, i|
      v("business_rules[#{i}] must have an 'id'") if r["id"].to_s.strip.empty?
      v("business_rules[#{i}] must have a 'predicate'") if r["predicate"].to_s.strip.empty?
    end
  end

  def check_acceptance_criteria
    v("acceptance_criteria must be non-empty — each rule needs observable proof") if acs.empty?
    acs.each_with_index do |a, i|
      %w[given when then covers outcome_type].each do |k|
        v("acceptance_criteria[#{i}] missing '#{k}'") if a[k].nil? || (a[k].respond_to?(:empty?) && a[k].empty?)
      end
      ot = a["outcome_type"]
      v("acceptance_criteria[#{i}] outcome_type '#{ot}' not in #{OUTCOME_TYPES.join('/')}") if ot && !OUTCOME_TYPES.include?(ot)
    end
  end

  def check_coverage
    covered = acs.flat_map { |a| Array(a["covers"]) }.to_set
    rules.each do |r|
      id = r["id"].to_s
      next if id.empty?
      v("business_rule '#{id}' has no acceptance_criteria covering it") unless covered.include?(id)
    end
  end

  def check_thresholds
    counts = Hash.new(0)
    acs.each { |a| Array(a["covers"]).each { |c| counts[c] += 1 } }
    rules.each do |r|
      next unless r["predicate"].to_s.match?(THRESHOLD) && r["predicate"].to_s.match?(/\d/)
      if counts[r["id"].to_s] < 2
        v("business_rule '#{r['id']}' is a threshold — needs >=2 ACs (the boundary AND just-outside it)")
      end
    end
  end

  def check_vague
    scan = []
    scan << ["goal", @doc["goal"].to_s]
    rules.each { |r| scan << ["business_rule '#{r['id']}' predicate", r["predicate"].to_s] }
    acs.each_with_index { |a, i| %w[given when then].each { |k| scan << ["acceptance_criteria[#{i}].#{k}", a[k].to_s] } }

    scan.each do |where, text|
      next if text.match?(/\d/) # a concrete number qualifies the statement
      # suffix-tolerant so inflections are caught too (appropriate->appropriately, old->older, quick->quickly)
      dc = text.downcase
      hits = VAGUE_TERMS.select { |t| dc.match?(/\b#{Regexp.escape(t)}(?:s|d|r|ly|st|er|est|ing|ness)?\b/) }
      hits += VAGUE_PHRASES.select { |p| dc.include?(p) }
      v("vague term(s) #{hits.inspect} in #{where}: \"#{text}\" — replace with a concrete value/enumeration") if hits.any?
    end
  end

  def check_budget
    budget = @doc["budget"]
    if budget.nil? || budget.to_s.strip.empty?
      v("no budget — size the card S, M or L (the context step where the build stops and reports); if it won't fit L, split this card")
    elsif !BUDGETS.include?(budget.to_s)
      v("budget '#{budget}' is not S, M or L — a card bigger than one session's L must be smaller: split this card")
    end
  end

  # Edges are { id, type: blocks }: "this card waits on <id>". A bare id reads as a blocks edge.
  def check_dependencies
    Array(@doc["dependencies"]).each_with_index do |edge, i|
      next if edge.is_a?(String) && !edge.strip.empty?
      unless edge.is_a?(Hash) && !edge["id"].to_s.strip.empty?
        v("dependencies[#{i}] needs an 'id' — write it as { id: <card id>, type: blocks }")
        next
      end
      type = edge.fetch("type", "blocks").to_s
      v("dependencies[#{i}] type '#{type}' is not one of #{EDGE_TYPES.join('/')}") unless EDGE_TYPES.include?(type)
    end
  end

  def check_glossary
    return if @glossary.empty?

    text = [@doc["title"], @doc["goal"], *rules.map { |r| r["predicate"] }, *acs.flat_map { |a| a.values_at("given", "when", "then") },
            *Array(@doc["out_of_scope"])].join("\n")
    @glossary.each do |avoid, term|
      next unless text.match?(/\b#{Regexp.escape(avoid)}(?:s|es)?\b/i)

      v("'#{avoid}' is an _Avoid_ word in GLOSSARY.md — use '#{term}'")
    end
  end

  def check_open_questions
    oqs = Array(@doc["open_questions"])
    return if oqs.empty?
    # A card with unresolved product/infra decisions is NOT-READY, regardless of
    # how the rest of the contract was modeled. The gate owns this, not the author.
    labels = oqs.map { |q| q.is_a?(Hash) ? (q["question"] || q.values.first) : q.to_s }
    v("open_questions unresolved (#{oqs.size}) — NOT-READY until answered: #{labels.join(' | ')}")
    # Each question carries the author's recommendation and what grounds it, so the human confirms or overrides.
    oqs.each_with_index do |q, i|
      next unless q.is_a?(Hash)

      recommended = q["recommended"]
      if recommended.to_s.strip.empty? || q["grounding"].to_s.strip.empty?
        v("open_questions[#{i}] has no recommended option with its grounding — add 'recommended' and 'grounding' (source or code)")
      elsif (options = Array(q["options"])).any? && !options.map(&:to_s).include?(recommended.to_s)
        v("open_questions[#{i}] recommends '#{recommended}', which is not one of its options #{options.inspect}")
      end
    end
  end

  def fail_structure
    warn "MALFORMED: top-level YAML is not a mapping"
    exit 2
  end

  def report
    if @violations.empty?
      puts "DoR: PASSED — #{@doc['id']} #{@doc['title']}"
      exit 0
    else
      puts "DoR: NOT-READY — #{@doc['id']} #{@doc['title']} (#{@violations.size} gap(s))"
      @violations.each_with_index { |m, i| puts "  #{i + 1}. #{m}" }
      exit 1
    end
  end
end

# The repo's GLOSSARY.md, nearest the card and no further up than the repo root: { avoid word => term }.
# Entries are "## Term" headings whose text has "_Avoid_: a, b, c." No glossary, no check.
def glossary_for(story_path)
  dir = File.dirname(File.expand_path(story_path))
  loop do
    file = File.join(dir, "GLOSSARY.md")
    return parse_glossary(File.read(file)) if File.file?(file)
    break if File.exist?(File.join(dir, ".git")) || File.dirname(dir) == dir

    dir = File.dirname(dir)
  end
  {}
end

def parse_glossary(text)
  text.split(/^## +/).drop(1).each_with_object({}) do |entry, map|
    term = entry.lines.first.strip
    avoid = entry[/_Avoid_:\s*([^.\n]+)/, 1] or next
    avoid.split(",").map(&:strip).reject(&:empty?).each { |word| map[word.downcase] = term }
  end
end

require "set"
path = ARGV[0] or abort("usage: ruby dor_lint.rb <story.yaml>")
begin
  doc = YAML.safe_load(File.read(path), permitted_classes: [Symbol])
rescue => e
  warn "MALFORMED: #{e.message}"
  exit 2
end
Lint.new(doc, glossary: glossary_for(path)).run
