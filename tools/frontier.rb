#!/usr/bin/env ruby
# frozen_string_literal: true

# The frontier: cards ready to start now. A card is on it when it is READY (passes the DoR lint), not
# done, and every card it waits on is done. product-manager dispatches only from here, so "what's next"
# is computed from the cards, never judged. Stdlib only.
#
#   ruby frontier.rb <stories-dir>     # local tracker: every *.yaml card under the dir, linted here
#   ruby frontier.rb --json <file|->   # any tracker: [{ id, title, status: open|done, ready, blocked_by: [ids] }]
#
# Exit 0 with the report, 2 on malformed input.

require "json"
require "rbconfig"
require "yaml"

LINT = File.join(__dir__, "dor_lint.rb")

def malformed(message)
  warn "MALFORMED: #{message}"
  exit 2
end

def edge_ids(dependencies)
  Array(dependencies).map { |edge| edge.is_a?(Hash) ? edge["id"].to_s : edge.to_s }.reject(&:empty?)
end

def local_cards(dir)
  malformed("#{dir} is not a directory") unless File.directory?(dir)
  Dir.glob(File.join(dir, "**", "*.{yaml,yml}")).sort.map do |path|
    doc = YAML.safe_load(File.read(path), permitted_classes: [Symbol])
    malformed("#{path} is not a card") unless doc.is_a?(Hash) && doc["id"]
    done = doc["status"].to_s == "done"
    ready = done || system(RbConfig.ruby, LINT, path, out: File::NULL, err: File::NULL)
    { "id" => doc["id"].to_s, "title" => doc["title"].to_s, "status" => done ? "done" : "open", "ready" => ready,
      "blocked_by" => edge_ids(doc["dependencies"]), "path" => path }
  rescue Psych::Exception => e
    malformed("#{path}: #{e.message}")
  end
end

def json_cards(source)
  cards = JSON.parse(source == "-" ? $stdin.read : File.read(source))
  malformed("expected a JSON list of cards") unless cards.is_a?(Array) && cards.all? { |c| c.is_a?(Hash) && c["id"] }
  cards.map { |c| c.merge("id" => c["id"].to_s, "blocked_by" => Array(c["blocked_by"]).map(&:to_s)) }
rescue JSON::ParserError, Errno::ENOENT => e
  malformed(e.message)
end

cards = ARGV[0] == "--json" ? json_cards(ARGV[1] || malformed("--json needs a file or -")) : local_cards(ARGV[0] || abort("usage: ruby frontier.rb <stories-dir> | --json <file|->"))
by_id = cards.to_h { |c| [c["id"], c] }
groups = { "FRONTIER" => [], "BLOCKED" => [], "NOT-READY" => [], "DONE" => [] }

cards.each do |card|
  next groups["DONE"] << "  #{card['id']}  #{card['title']}" if card["status"] == "done"
  next groups["NOT-READY"] << "  #{card['id']}  #{card['title']}" unless card["ready"]

  waiting = card["blocked_by"].filter_map do |id|
    blocker = by_id[id]
    next "#{id} (unknown card)" unless blocker
    "#{id} (open)" unless blocker["status"] == "done"
  end
  if waiting.empty?
    groups["FRONTIER"] << ["  #{card['id']}", card["title"], card["path"]].compact.join("  ")
  else
    groups["BLOCKED"] << "  #{card['id']}  waits on #{waiting.join(', ')}"
  end
end

notes = { "FRONTIER" => "READY, not done, every blocker done: start any of these",
          "BLOCKED" => "READY, waiting on a card that isn't done",
          "NOT-READY" => "fails the DoR lint: run dor_lint on it",
          "DONE" => "closed" }
groups.each do |name, lines|
  puts "#{name} (#{lines.size}): #{notes[name]}"
  puts lines
end
