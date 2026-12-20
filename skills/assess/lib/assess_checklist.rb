# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "yaml"

require_relative "assessment_page"
require_relative "assessment_store"

# The six steps of one assessment, marked as each one finishes, in order. It follows
# review_checklist.rb, with two differences.
#
# The evidence has named fields. Step 2 cannot be marked without the two sentences, the questions
# and the owner's answers, each as its own field, so "asked the owner" with nothing quoted is refused.
#
# Two steps are checked and not only reported. Step 4 reads the data file and counts the sheets of
# the PDF. Step 6 looks up the record and copies it, with the PDF, next to the card as the proof that
# the dispatch gate reads.
#
# THE HONEST LIMIT, as in the review checklist: the other fields are self-reported. An agent can
# write an answer the owner never gave. What this buys is that a skipped step becomes a false statement
# in a file a person can read, and that the deep work cannot be marked before the check with the owner.
module Assess
  class AssessChecklist
    class Error < StandardError; end

    FILE = "steps.json"
    MOST_QUESTIONS = 4

    Step = Struct.new(:key, :title, :fields, keyword_init: true)

    STEPS = [
      Step.new(key: "first_look", title: "First look", fields: {
        "ticket" => "The ticket key alone, the same as ticket.key in assessment.json, such as ABC-1234. No title.",
        "linked_tickets" => "The linked tickets and the tickets on the same subject that you read, or \"none\".",
        "pull_requests" => "The pull request numbers found, or \"none\".",
        "attachments" => "The attachment files downloaded and the folder they are in, or \"none\".",
        "architecture_docs" => "The architecture docs opened, for each app the ticket can touch.",
      }),
      Step.new(key: "check_with_owner", title: "Check with the owner", fields: {
        "sentences" => "The two sentences shown to the owner.",
        "questions" => "The questions asked, one on each line, or \"none\". Four at most.",
        "answers" => "The owner's reply, quoted. It confirms or corrects the two sentences and answers each question.",
      }),
      Step.new(key: "deep_work", title: "Deep work", fields: {
        "counts" => "For each data count: the query and the date of the data. Or \"none\".",
        "searches" => "For each \"nothing else uses it\": the search that was run. Or \"none\".",
      }),
      Step.new(key: "write_page", title: "Write the page", fields: {}),
      Step.new(key: "owner_decides", title: "The owner decides", fields: {
        "decision" => "The owner's decision, quoted.",
      }),
      Step.new(key: "hand_over", title: "Hand over", fields: {
        "record" => "The record id that bin/assess_record printed.",
        "card" => "The path of the card's YAML in stories/, or \"none\" when the ticket has no card yet.",
        "architecture_docs" => "The additions proposed to the architecture docs, or \"none\".",
        "core_areas" => "The additions proposed to the core areas file, or \"none\".",
      }),
    ].freeze

    KEYS = STEPS.map(&:key).freeze

    attr_reader :path

    def self.step(key)
      STEPS.find { |step| step.key == key } or raise Error, "unknown step #{key.inspect}. Steps: #{KEYS.join(", ")}"
    end

    # The store is opened only by the hand-over step, so the earlier steps never create it.
    def initialize(dir, store: nil)
      @dir = dir
      @path = File.join(dir, FILE)
      @store = store
    end

    def done = File.exist?(@path) ? JSON.parse(File.read(@path)).fetch("steps") : {}

    def done?(key) = done.key?(key)

    def pending = KEYS.reject { |key| done?(key) }

    def complete? = pending.empty?

    def complete!(key, evidence)
      step = self.class.step(key)
      missing = KEYS[0...KEYS.index(key)].reject { |earlier| done?(earlier) }
      raise Error, "cannot mark #{key}: #{missing.join(", ")} not done yet. Next is #{missing.first}." unless missing.empty?

      evidence = fields_of(step, evidence)
      evidence = send("check_#{key}", evidence) if respond_to?("check_#{key}", true)

      steps = done
      steps[key] = { "at" => Time.now.utc.iso8601, "evidence" => evidence }
      File.write(@path, "#{JSON.pretty_generate("steps" => steps)}\n")
      self
    end

    def report
      STEPS.map do |step|
        entry = done[step.key]
        detail = entry ? entry["evidence"].values.first.to_s.lines.first.to_s.strip[0, 80] : needs(step).first[0, 80]
        format("  %s %-18s %-22s %s", entry ? "[x]" : "[ ]", step.key, step.title, detail)
      end.join("\n")
    end

    def needs(step)
      return ["nothing from you. It reads assessment.json and counts the sheets of the PDF."] if step.fields.empty?

      step.fields.map { |field, prompt| "#{field}: #{prompt}" }
    end

    private

    def fields_of(step, evidence)
      unknown = evidence.keys - step.fields.keys
      raise Error, "#{step.key} has no field #{unknown.first}. Fields: #{step.fields.keys.join(", ")}" unless unknown.empty?

      step.fields.each do |field, prompt|
        raise Error, "#{step.key} needs #{field}: #{prompt}" if evidence[field].to_s.strip.empty?
      end
      evidence.transform_values { |text| text.to_s.strip }
    end

    def check_first_look(evidence)
      key = evidence["ticket"]
      raise Error, "ticket #{key.inspect} is not a ticket key. Give the key alone, no title. #{Assessment::KEY_HINT}" unless key.match?(Assessment::KEY)

      evidence
    end

    def check_check_with_owner(evidence)
      questions = evidence["questions"]
      count = questions.casecmp?("none") ? 0 : questions.lines.count { |line| !line.strip.empty? }
      raise Error, "#{count} questions, the step allows 0 to #{MOST_QUESTIONS}. Ask only what you cannot find yourself." if count > MOST_QUESTIONS

      evidence
    end

    def check_write_page(_evidence)
      json = File.join(@dir, "assessment.json")
      raise Error, "no assessment.json in #{@dir}" unless File.file?(json)

      assessment = Assessment.load(json).validate!
      key = done.dig("first_look", "evidence", "ticket")
      raise Error, "assessment.json is for #{assessment["ticket"]["key"]}, but first_look is for #{key}." unless assessment["ticket"]["key"] == key

      pdf = File.join(@dir, "#{assessment["ticket"]["key"]}-assessment.pdf")
      raise Error, "no #{File.basename(pdf)} in #{@dir}. Run bin/assess_page." unless File.file?(pdf)
      raise Error, "#{File.basename(pdf)} is older than assessment.json. Run bin/assess_page again." if File.mtime(pdf) < File.mtime(json)

      sheets = AssessmentPage.sheets(pdf)
      raise Error, "#{File.basename(pdf)} has #{sheets} sheets, needs exactly #{AssessmentPage::SHEETS}." unless sheets == AssessmentPage::SHEETS

      { "checked" => "assessment.json is valid. #{File.basename(pdf)} has #{sheets} sheets." }
    rescue Assessment::Invalid => e
      raise Error, e.message
    end

    def check_hand_over(evidence)
      id = evidence["record"]
      row = (@store ||= AssessmentStore.new).find(id)
      raise Error, "no recorded assessment has id #{id}. Run bin/assess_record and give the id it prints." unless row

      ticket = done.dig("first_look", "evidence", "ticket")
      raise Error, "record #{id} is for #{row["ticket"]}, not #{ticket}." unless row["ticket"] == ticket
      raise Error, "record #{id} has no decision. Record it again with --decision \"<the owner's words>\"." if row["decision"].to_s.strip.empty?

      return evidence if evidence["card"].casecmp?("none")

      evidence.merge("proof" => copy_proof(evidence["card"], row))
    end

    # The proof goes next to the card, stories/<id>.assessment/, so the dispatch gate can check it in
    # the repo. Each file is written under a temporary name and renamed, and a new assessment replaces
    # the old proof; the history stays in the home folder.
    def copy_proof(card, row)
      card = File.expand_path(card)
      raise Error, "no card at #{card}. Give the path of its YAML in stories/, or \"none\"." unless File.file?(card)

      card_id = (YAML.safe_load_file(card) || {})["id"].to_s
      raise Error, "#{card} has no id." if card_id.strip.empty?

      pdf = File.join(@dir, "#{row["ticket"]}-assessment.pdf")
      raise Error, "no #{File.basename(pdf)} in #{@dir}. Run bin/assess_page." unless File.file?(pdf)

      proof = File.join(File.dirname(card), "#{card_id}.assessment")
      FileUtils.mkdir_p(proof)
      place(File.join(proof, "record.json")) { |temp| File.write(temp, "#{JSON.pretty_generate(row)}\n") }
      place(File.join(proof, "assessment.pdf")) { |temp| FileUtils.cp(pdf, temp) }
      proof
    rescue Psych::Exception => e
      raise Error, "#{card} is not readable YAML: #{e.message}"
    rescue SystemCallError => e
      raise Error, "could not write the proof next to #{card}: #{e.message}"
    end

    def place(file)
      temp = "#{file}.#{Process.pid}.tmp"
      yield temp
      File.rename(temp, file)
    end
  end
end
