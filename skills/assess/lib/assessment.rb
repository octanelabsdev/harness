# frozen_string_literal: true

require "json"

# One ticket's assessment, as data. The assess skill writes assessment.json and nothing else by
# hand; template/page.html.erb turns it into the three sheets.
#
# This class is the gate between the two. It refuses a file with a section left out, a finding
# with no tag, or a count with no date, and each refusal names the section. A section that is
# empty on purpose is still written: "none" is an answer, and a missing row cannot be told from a
# row nobody thought about.
#
# THE HONEST LIMIT: it checks that each part is present and well formed. It cannot check that a
# finding marked "read" was read, or that a count marked as a count is the only count on the page.
module Assess
  class Assessment
    class Invalid < StandardError; end

    # A ticket key names the ticket's folder and its PDF, so it holds no space and no "#" (Chrome would
    # read the rest of the file's URL as an anchor).
    KEY = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
    KEY_HINT = "Write a tracker's number as PREFIX-<number>: \"Fizzy #1805\" is FIZZY-1805."
    TOP_LINES = %w[ready not_ready cannot_assess].freeze
    KINDS = %w[adds changes removes fixes].freeze
    COLORS = %w[green yellow red].freeze
    TAGS = %w[read inferred from_owner].freeze
    GRADES = %w[high medium low].freeze
    REACH = %w[narrow medium wide].freeze
    SLOTS = %w[blocks decide can_wait].freeze
    ANSWERS = %w[yes no].freeze
    POINTS = [1, 2, 3, 5, 8, 13, 21].freeze

    # The fixed rows. The page prints the label; the data file uses the key.
    CHECKS = {
      "understand" => "Do I understand the request?",
      "fit" => "Do the requirements fit together?",
      "solution" => "Is the proposed solution right?",
      "architecture" => "What does it cost the architecture?",
      "pieces" => "One piece of work or several?",
    }.freeze

    SUPPORTING_WORK = {
      "outside_service" => "Outside service",
      "endpoint" => "New or changed endpoint",
      "database_change" => "Database change",
      "old_records" => "Fix for old records",
      "another_app" => "Another app",
      "batch_or_job" => "Nightly batch or job",
      "permissions" => "Permissions",
      "settings_or_keys" => "Settings or keys",
    }.freeze

    FLAGS = {
      "money" => "Money",
      "login" => "Login and permissions",
      "database_structure" => "Database structure",
      "deletes_data" => "Deletes data",
      "core_logic" => "Core logic",
    }.freeze

    EFFORT = {
      "decide_first" => "Decide first",
      "code" => "Code",
      "tests" => "Tests",
      "approvals" => "Your approvals",
      "screen_check" => "Check on the screen",
      "unknowns" => "Unknowns",
    }.freeze

    # A large fact is missing, so the step ends with one question for one named person. Nothing
    # that presents a choice or a number may be in the file.
    REFUSED_WHEN_CANNOT_ASSESS = %w[options estimate recommendation].freeze
    NEEDED_WHEN_CANNOT_ASSESS = %w[ticket data_as_of summary plain_words questions_for_others].freeze

    # In page order. A list that can be empty must still be present.
    SECTIONS = %w[
      ticket data_as_of summary kind plain_words checks picture questions_for_owner findings options
      supporting_work flags blast_radius edge_cases effort estimate recommendation not_checked
      blind_spots questions_for_others
    ].freeze
    MAY_BE_EMPTY = %w[questions_for_owner edge_cases blind_spots questions_for_others].freeze

    attr_reader :data

    def self.load(path)
      new(JSON.parse(File.read(path)))
    rescue JSON::ParserError => e
      raise Invalid, "#{File.basename(path)} is not valid JSON: #{e.message.lines.first.to_s.strip}"
    end

    def initialize(data)
      @data = data
    end

    def [](key) = @data[key]

    def cannot_assess? = @data["top_line"] == "cannot_assess"

    # An epic lists its pieces of work, each with its own points. A ticket has one number.
    def epic? = @data.is_a?(Hash) && @data.key?("pieces")

    def points
      return @data.dig("estimate", "points") unless epic?

      @data["pieces"].sum { |piece| piece["points"].to_i }
    end

    def valid? = problems.empty?

    def validate!
      found = problems
      raise Invalid, found.join("\n") unless found.empty?

      self
    end

    # Every problem, not the first one: the skill fixes the data file in one pass.
    def problems
      return ["the file must hold one JSON object"] unless @data.is_a?(Hash)

      @problems = []
      one_of("top_line", @data["top_line"], TOP_LINES)
      cannot_assess? ? check_cannot_assess : check_full_page
      @problems
    end

    private

    def check_cannot_assess
      REFUSED_WHEN_CANNOT_ASSESS.each do |key|
        next unless @data.key?(key)

        @problems << "#{key}: remove it. cannot_assess has no options, estimate or recommendation"
      end
      return unless present(NEEDED_WHEN_CANNOT_ASSESS, may_be_empty: ["questions_for_others"])

      check_ticket
      check_fields("summary", @data["summary"], %w[headline detail])
      check_fields("plain_words", @data["plain_words"], %w[text])
      check_questions_for_others
      return unless @data["questions_for_others"].empty?

      @problems << "questions_for_others: cannot_assess needs one question for one named person"
    end

    def check_full_page
      return unless present(SECTIONS, may_be_empty: MAY_BE_EMPTY)

      check_ticket
      check_fields("summary", @data["summary"], %w[headline detail])
      one_of("kind", @data["kind"], KINDS)
      check_fields("plain_words", @data["plain_words"], %w[text confirmed_on])
      check_fixed_rows("checks", CHECKS, "check") { |name, row| one_of("#{name}: color", row["color"], COLORS) }
      check_picture
      check_questions_for_owner
      check_findings
      check_options
      check_fixed_rows("supporting_work", SUPPORTING_WORK, "row") { |name, row| one_of("#{name}: answer", row["answer"], ANSWERS) }
      check_fixed_rows("flags", FLAGS, "row") { |name, row| one_of("#{name}: answer", row["answer"], ANSWERS) }
      check_blast_radius
      check_graded("edge_cases", %w[case happens suggest])
      check_pieces if epic?
      check_effort
      check_estimate
      check_fields("recommendation", @data["recommendation"], %w[option why against])
      check_strings("not_checked")
      check_graded("blind_spots", %w[title pm_sees truth if_ignored tell_or_ask])
      check_strings("does_not_change") if @data.key?("does_not_change")
      check_questions_for_others
    end

    # Returns false when a section is missing, so the checks below never read a nil section.
    def present(sections, may_be_empty:)
      missing = sections.reject do |key|
        value = @data[key]
        may_be_empty.include?(key) ? value.is_a?(Array) : filled?(value)
      end
      missing.each { |key| @problems << "#{key}: the section is missing" }
      missing.empty?
    end

    def filled?(value)
      case value
      when String then !value.strip.empty?
      when Array, Hash then !value.empty?
      else !value.nil?
      end
    end

    def one_of(name, value, allowed, hint = nil)
      return true if allowed.include?(value)

      separator = name.include?(":") ? " " : ": "
      @problems << "#{name}#{separator}must be one of #{allowed.join(", ")}; got #{value.inspect}#{hint}"
      false
    end

    def check_fields(name, hash, fields)
      return @problems << "#{name}: must be an object" unless hash.is_a?(Hash)

      fields.each { |field| @problems << "#{name}: #{field} is empty" unless filled?(hash[field]) }
    end

    def each_row(section)
      rows = @data[section]
      return @problems << "#{section}: must be a list" unless rows.is_a?(Array)

      rows.each_with_index do |row, index|
        name = "#{section} #{index + 1}"
        row.is_a?(Hash) ? yield(name, row) : @problems << "#{name}: must be an object"
      end
    end

    def check_ticket
      check_fields("ticket", @data["ticket"], %w[key title assessed_on read])
      key = @data["ticket"].is_a?(Hash) && @data["ticket"]["key"]
      return unless key.is_a?(String) && !key.strip.empty? && !key.match?(KEY)

      @problems << "ticket: key #{key.inspect} must be letters, digits, dots, dashes or underscores. #{KEY_HINT}"
    end

    # The fixed tables: every row, in the page's order, each with its text.
    def check_fixed_rows(section, fixed, key_field)
      rows = @data[section]
      return @problems << "#{section}: must be a list" unless rows.is_a?(Array) && rows.all?(Hash)

      keys = rows.map { |row| row[key_field] }
      unless keys == fixed.keys
        missing = fixed.keys - keys
        detail = missing.empty? ? "Expected: #{fixed.keys.join(", ")}" : "Missing: #{missing.join(", ")}"
        return @problems << "#{section}: #{rows.size} rows, needs all #{fixed.size} in order. #{detail}"
      end

      rows.each do |row|
        name = "#{section} #{row[key_field]}"
        yield(name, row)
        text_field = section == "checks" ? "answer" : "text"
        @problems << "#{name}: #{text_field} is empty" unless filled?(row[text_field])
      end
    end

    def check_picture
      picture = @data["picture"]
      return @problems << "picture: must be an object" unless picture.is_a?(Hash)

      @problems << "picture: note is empty" unless filled?(picture["note"])
      return if filled?(picture["flows"]) || filled?(picture["panels"])

      @problems << "picture: needs flows or panels"
    end

    def check_questions_for_owner
      each_row("questions_for_owner") do |name, row|
        next unless one_of("#{name}: slot", row["slot"], SLOTS)

        check_fields(name, row, %w[question why])
        next unless row["slot"] == "decide"

        one_of("#{name}: differs_by", row["differs_by"], %w[cost risk],
               ". A choice with the same cost and risk is a detail for the plan")
        @problems << "#{name}: a Decide question needs two answers" unless Array(row["answers"]).size >= 2
      end
    end

    def check_findings
      each_row("findings") do |name, row|
        next unless one_of("#{name}: tag", row["tag"], TAGS)

        fields = row["tag"] == "from_owner" ? %w[text] : %w[text where]
        check_fields(name, row, fields)
        next unless row["count"] && !filled?(row["data_as_of"])

        @problems << "#{name}: a count needs data_as_of, the date of the data"
      end
    end

    def check_options
      size = @data["options"].size
      @problems << "options: #{size} given, the page holds 2 to 4" unless (2..4).cover?(size)
      each_row("options") { |name, row| check_fields(name, row, %w[letter name what cost give_up]) }
    end

    def check_blast_radius
      radius = @data["blast_radius"]
      check_fields("blast_radius", radius, %w[changed code people other_apps saved_data undo])
      one_of("blast_radius: grade", radius["grade"], REACH) if radius.is_a?(Hash)
    end

    def check_graded(section, fields)
      each_row(section) do |name, row|
        one_of("#{name}: grade", row["grade"], GRADES)
        check_fields(name, row, fields)
      end
    end

    def check_effort
      effort = @data["effort"]
      return @problems << "effort: must be an object" unless effort.is_a?(Hash)

      @problems << "effort: option is empty" unless filled?(effort["option"])
      return (@problems << "effort: remove rows. An epic lists its pieces" if effort.key?("rows")) if epic?

      rows = effort["rows"]
      keys = rows.is_a?(Array) ? rows.map { |row| row.is_a?(Hash) && row["row"] } : []
      unless keys == EFFORT.keys
        return @problems << "effort: #{keys.size} rows, needs all #{EFFORT.size} in order: #{EFFORT.keys.join(", ")}"
      end

      rows.each { |row| check_fields("effort #{row["row"]}", row, %w[size text]) }
    end

    def check_estimate
      estimate = @data["estimate"]
      return @problems << "estimate: must be an object" unless estimate.is_a?(Hash)

      if epic?
        @problems << "estimate: remove points. The page adds up the pieces" if estimate.key?("points")
      else
        one_of("estimate: points", estimate["points"], POINTS)
      end
      @problems << "estimate: argument is empty" unless filled?(estimate["argument"])
    end

    def check_pieces
      each_row("pieces") do |name, row|
        check_fields(name, row, %w[name app text])
        one_of("#{name}: points", row["points"], POINTS)
      end
      @problems << "pieces: an epic needs at least one piece of work" if @data["pieces"] == []
    end

    def check_strings(section)
      list = @data[section]
      return if list.is_a?(Array) && list.all? { |item| item.is_a?(String) && filled?(item) }

      @problems << "#{section}: must be a list of sentences"
    end

    def check_questions_for_others
      each_row("questions_for_others") { |name, row| check_fields(name, row, %w[to text]) }
    end
  end
end
